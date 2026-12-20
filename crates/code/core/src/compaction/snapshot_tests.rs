use super::*;
use crate::compaction::{compact_messages_deterministic, CompactionBudget, CompactionSource};
use crate::llm::{ContentBlock, Message};
use crate::tools::ArtifactStore;

fn tool_use_msg(id: &str, name: &str, input: serde_json::Value) -> Message {
    Message {
        role: "assistant".to_string(),
        content: vec![ContentBlock::ToolUse {
            id: id.to_string(),
            name: name.to_string(),
            input,
        }],
        ..Message::assistant("")
    }
}

fn tool_result_msg(tool_use_id: &str, text: &str, is_error: bool) -> Message {
    Message::tool_result(tool_use_id, text, is_error)
}

#[test]
fn compaction_mode_closed_set_and_default_wire_stability() {
    for mode in [
        CompactionModeV1::Llm,
        CompactionModeV1::DeterministicSnapshot,
    ] {
        assert_eq!(CompactionModeV1::parse(mode.as_str()).unwrap(), mode);
    }
    let err = CompactionModeV1::parse("summary_only").unwrap_err();
    assert!(
        err.contains("llm") && err.contains("deterministic_snapshot"),
        "{err}"
    );

    let cfg = crate::store::SessionConfig::default();
    let json = serde_json::to_string(&cfg).unwrap();
    assert!(
        !json.contains("compaction_mode"),
        "default mode must be omitted to preserve pinned checkpoint digests: {json}"
    );
    assert!(
        !json.contains("deterministic_snapshot_max_bytes"),
        "default snapshot budget must be omitted: {json}"
    );
}

#[test]
fn snapshot_budget_validates_bounds_fail_closed() {
    assert!(DeterministicSnapshotBudget::new(0).is_err());
    assert!(DeterministicSnapshotBudget::new(MIN_DETERMINISTIC_SNAPSHOT_MAX_BYTES - 1).is_err());
    assert!(DeterministicSnapshotBudget::new(MAX_DETERMINISTIC_SNAPSHOT_MAX_BYTES + 1).is_err());
    assert_eq!(
        DeterministicSnapshotBudget::new(MIN_DETERMINISTIC_SNAPSHOT_MAX_BYTES)
            .unwrap()
            .max_bytes(),
        MIN_DETERMINISTIC_SNAPSHOT_MAX_BYTES
    );
    assert_eq!(
        DeterministicSnapshotBudget::new(MAX_DETERMINISTIC_SNAPSHOT_MAX_BYTES)
            .unwrap()
            .max_bytes(),
        MAX_DETERMINISTIC_SNAPSHOT_MAX_BYTES
    );
    assert_eq!(
        DeterministicSnapshotBudget::default().max_bytes(),
        DEFAULT_DETERMINISTIC_SNAPSHOT_MAX_BYTES
    );
}

#[test]
fn mechanical_extractor_tracks_error_resolution_mutations_commands_and_artifacts() {
    let valid_uri = format!("aster://tool-output/bash/{}", "a".repeat(64));
    let invalid_uri = format!("aster://tool-output/bash/{}", "a".repeat(12));
    let messages = vec![
        // Freeform prose mentioning filenames/commands must NOT be guessed as tool mutations.
        Message::user("Maybe edit src/phantom.rs or run rm -rf /tmp/fake later."),
        tool_use_msg(
            "call-1",
            "read",
            serde_json::json!({"file_path": "src/auth.rs"}),
        ),
        tool_result_msg("call-1", "fn verify() {}", false),
        // Reading an artifact URI must not pollute read_files.
        tool_use_msg(
            "call-2",
            "read",
            serde_json::json!({"file_path": valid_uri}),
        ),
        tool_result_msg("call-2", "1\tartifact line", false),
        // Command fails first, then succeeds -> error resolves!
        tool_use_msg(
            "call-3",
            "bash",
            serde_json::json!({"command": "cargo test -p aster-core"}),
        ),
        tool_result_msg(
            "call-3",
            &format!(
                "error[E0425]: missing foo\n[Full output artifact: {valid_uri}] bad: {invalid_uri}"
            ),
            true,
        ),
        tool_use_msg(
            "call-4",
            "edit",
            serde_json::json!({"file_path": "src/auth.rs"}),
        ),
        tool_result_msg("call-4", "edited src/auth.rs", false),
        tool_use_msg(
            "call-5",
            "bash",
            serde_json::json!({"command": "cargo test -p aster-core"}),
        ),
        tool_result_msg("call-5", "test result: ok. 12 passed", false),
        // Different command fails and remains unresolved.
        tool_use_msg(
            "call-6",
            "bash",
            serde_json::json!({"command": "cargo clippy -p aster-core"}),
        ),
        tool_result_msg("call-6", "warning: unused variable x", true),
    ];

    let events = extract_session_events_from_messages(&messages);
    assert_eq!(events.total_tool_calls, 6);
    assert_eq!(events.resolved_error_count, 1);
    assert_eq!(events.unresolved_errors.len(), 1);
    assert_eq!(
        events.unresolved_errors[0].target_key.as_deref(),
        Some("cargo clippy -p aster-core")
    );
    assert_eq!(events.mutated_files.len(), 1);
    assert_eq!(events.mutated_files[0].path, "src/auth.rs");
    assert!(events.mutated_files[0].succeeded);
    assert_eq!(events.commands.len(), 2);
    assert_eq!(events.commands[0].count, 2);
    assert!(events.commands[0].succeeded);
    assert!(!events.commands[1].succeeded);
    assert_eq!(events.artifacts, vec![valid_uri.clone()]);
    assert_eq!(
        extract_valid_artifact_uris(&format!("see `{valid_uri}` and ({valid_uri})")),
        vec![valid_uri.clone(), valid_uri]
    );
    assert_eq!(events.read_files, vec!["src/auth.rs".to_string()]);
}

#[test]
fn priority_tier_admission_is_monotonic_and_strictly_bounded_under_utf8() {
    let mut events = DeterministicSessionEvents::default();
    for i in 0..10 {
        events.unresolved_errors.push(ToolFailureRecord {
            tool_name: "bash".into(),
            target_key: Some(format!("cmd_{i}_测试🚀")),
            summary: format!("failure detail {i} {}", "错误详情".repeat(12)),
        });
        events.mutated_files.push(FileMutationRecord {
            path: format!("crates/mod_{i}/文件.rs"),
            operation: "edit".into(),
            succeeded: true,
            count: 1,
        });
        events.commands.push(CommandExecutionRecord {
            tool_name: "bash".into(),
            command: format!("cargo check --package pkg_{i}"),
            succeeded: true,
            count: 1,
        });
        events
            .artifacts
            .push(format!("aster://tool-output/bash/{:064x}", i + 1));
        events.read_files.push(format!("docs/readme_{i}.md"));
    }

    for max_bytes in [256usize, 512, 1_024, 2_048, 4_096] {
        let budget = DeterministicSnapshotBudget::new(max_bytes).unwrap();
        let snap = render_deterministic_snapshot(&events, Some("Keep error focus 重点🙂"), budget);
        assert!(
            snap.body.len() <= max_bytes,
            "max_bytes={max_bytes}, got {}",
            snap.body.len()
        );
        assert_eq!(snap.report.bytes_used, snap.body.len());

        // Monotonicity: once any tier is truncated, no strictly lower tier is included.
        if let Some(first_truncated) = snap.report.tiers_truncated.iter().copied().min() {
            for &included in &snap.report.tiers_included {
                assert!(
                    included <= first_truncated,
                    "lower tier {included:?} admitted after higher tier {first_truncated:?} truncated (max_bytes={max_bytes})"
                );
            }
        }
    }
}

#[tokio::test]
async fn compact_messages_deterministic_uses_zero_llm_seals_obligations_and_retains_source() {
    let store = ArtifactStore::new();
    let bash_uri = format!("aster://tool-output/bash/{}", "c".repeat(64));
    let messages = vec![
        Message::user(
            "Ship deterministic PreCompact snapshots.\nMust not: add external network calls.\nRequired steps:\n- [ ] Verify snapshot budget",
        ),
        tool_use_msg(
            "t1",
            "edit",
            serde_json::json!({"file_path": "crates/code/core/src/compaction/snapshot.rs"}),
        ),
        tool_result_msg("t1", "ok", false),
        tool_use_msg(
            "t2",
            "bash",
            serde_json::json!({"command": "cargo test --locked -p aster-core"}),
        ),
        tool_result_msg(
            "t2",
            &format!("assertion failed on line 42\n[Full output artifact: {bash_uri}]"),
            true,
        ),
        Message::assistant("Investigating failure on line 42."),
        Message::user("Continue fixing line 42."),
    ];

    let budget = CompactionBudget::for_auto_compaction(16_384, 0.8, 0)
        .with_mode(CompactionModeV1::DeterministicSnapshot)
        .with_snapshot_budget(DeterministicSnapshotBudget::new(2_048).unwrap());
    let original = CompactionSource::from_messages(Some(&store), &messages)
        .await
        .unwrap();

    let compacted = compact_messages_deterministic(
        "det-session",
        &messages,
        budget,
        Some("Preserve failing test context"),
        None,
        original,
    )
    .await
    .unwrap()
    .expect("compacted");

    assert!(compacted.summary.contains("## Goal"));
    assert!(compacted
        .summary
        .contains("Must not: add external network calls."));
    assert!(compacted.summary.contains("Verify snapshot budget"));
    assert!(compacted.summary.contains("## Focus"));
    assert!(compacted.summary.contains("## Unresolved errors"));
    assert!(compacted.summary.contains("assertion failed on line 42"));
    assert!(compacted.summary.contains("## Modified files"));
    assert!(compacted
        .summary
        .contains("crates/code/core/src/compaction/snapshot.rs"));
    assert!(compacted.summary.contains("## Retained artifacts"));
    assert!(compacted.summary.contains(&bash_uri));
    assert!(compacted.summary.contains("## Compaction source"));
    assert!(compacted
        .summary
        .contains("aster://tool-output/compaction/"));
}

#[test]
fn user_request_excerpts_and_multiline_error_tail_survive_deterministically() {
    let valid_uri = format!("aster://tool-output/bash/{}", "b".repeat(64));
    let prior_summary = format!(
        "{}## Focus\n- old summary text that must not recurse",
        crate::prompts::CONTEXT_SUMMARY_PREFIX
    );
    let messages = vec![
        Message::user(&prior_summary),
        Message::user("Ticket AUDIT-6194:\nFix tax calculation in tax.py."),
        tool_use_msg(
            "e1",
            "bash",
            serde_json::json!({"command": "python3 test_tax.py"}),
        ),
        tool_result_msg(
            "e1",
            &format!(
                "Tool exit code: 1\nCaptured stdout (142 UTF-8 bytes):\nTraceback (most recent call last):\n  File \"test_tax.py\", line 2, in <module>\n    assert tax.calc_tax(100) == 8.0\nAssertionError: tax_rate_mismatch_8842\nCaptured stderr (0 UTF-8 bytes):\n[Full output artifact: {valid_uri}]"
            ),
            true,
        ),
        Message::user("Middle steering turn"),
        Message::user("Keep original rounding behavior intact."),
    ];

    let events = extract_session_events_from_messages(&messages);
    assert_eq!(
        events.user_requests,
        vec![
            "Ticket AUDIT-6194: Fix tax calculation in tax.py.".to_string(),
            "Keep original rounding behavior intact.".to_string(),
        ]
    );
    assert_eq!(events.unresolved_errors.len(), 1);
    let err_summary = &events.unresolved_errors[0].summary;
    assert!(err_summary.starts_with("(exit 1) "), "{err_summary}");
    assert!(
        err_summary.contains("Traceback (most recent call last):"),
        "{err_summary}"
    );
    assert!(
        err_summary.contains("AssertionError: tax_rate_mismatch_8842"),
        "{err_summary}"
    );
    assert!(
        !err_summary.contains("Captured stderr"),
        "stream envelope footer must not mask terminal error line: {err_summary}"
    );
    assert!(
        !err_summary.contains("aster://tool-output/"),
        "artifact footer must not mask terminal error line: {err_summary}"
    );
    assert!(err_summary.len() <= MAX_ITEM_DISPLAY_BYTES);

    let snap = render_deterministic_snapshot(&events, None, DeterministicSnapshotBudget::default());
    assert!(snap.body.contains("## Focus"), "{}", snap.body);
    assert!(
        snap.body
            .contains("[initial user request] Ticket AUDIT-6194:"),
        "{}",
        snap.body
    );
    assert!(
        snap.body
            .contains("[latest user request] Keep original rounding behavior intact."),
        "{}",
        snap.body
    );
    assert!(
        !snap.body.contains("old summary text that must not recurse"),
        "{}",
        snap.body
    );
    assert!(
        snap.body.contains("AssertionError: tax_rate_mismatch_8842"),
        "{}",
        snap.body
    );
    assert!(snap.body.len() <= snap.report.max_bytes);

    // Folded fact-log extraction must stay mechanically consistent.
    let folded = vec![
        format!("user\n{prior_summary}"),
        "user\nTicket AUDIT-6194:\nFix tax calculation in tax.py.".to_string(),
        format!(
            "tool-error\nTraceback (most recent call last):\nAssertionError: tax_rate_mismatch_8842\n[Full output artifact: {valid_uri}]"
        ),
        "user\nKeep original rounding behavior intact.".to_string(),
    ];
    let folded_events = extract_session_events_from_folded(&folded);
    assert_eq!(folded_events.user_requests, events.user_requests);
    assert!(folded_events.unresolved_errors[0]
        .summary
        .contains("AssertionError: tax_rate_mismatch_8842"));
}
