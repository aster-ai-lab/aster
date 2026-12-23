#![cfg(test)]

use super::*;

fn user_fact(key: &str, text: &str) -> NewFact {
    NewFact {
        kind: "user.message".into(),
        key: key.into(),
        payload: serde_json::json!({ "text": text }),
    }
}

fn log_with(dir: &tempfile::TempDir, count: u64) -> FileLog {
    let log = FileLog::open(dir.path()).unwrap();
    for seq in 1..=count {
        log.append(
            "thread-1",
            &[user_fact(&format!("m-{seq}"), &format!("note {seq}"))],
            None,
        )
        .unwrap();
    }
    log
}

#[test]
fn truncate_after_keeps_the_prefix_and_reports_the_removed_count() {
    let dir = tempfile::tempdir().unwrap();
    let log = log_with(&dir, 5);
    let removed = log.truncate_after("thread-1", 3).unwrap();
    assert_eq!(removed, 2);
    let facts = log.read("thread-1").unwrap();
    assert_eq!(facts.len(), 3);
    assert_eq!(facts.last().unwrap().seq, 3);
    assert_eq!(facts.last().unwrap().key, "m-3");
    // The rewrite must survive a reopen and stay owner-only.
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let file = dir.path().join("thread-1.jsonl");
        assert_eq!(
            std::fs::metadata(&file).unwrap().permissions().mode() & 0o777,
            0o600,
            "the rewritten fact log must stay owner-only"
        );
    }
    let reopened = FileLog::open(dir.path()).unwrap();
    assert_eq!(reopened.read("thread-1").unwrap().len(), 3);
    // The next append continues the retained timeline: seq 4 is free again.
    reopened
        .append("thread-1", &[user_fact("m-after-fork", "next")], None)
        .unwrap();
    let facts = reopened.read("thread-1").unwrap();
    assert_eq!(facts.last().unwrap().seq, 4);
    assert_eq!(facts.last().unwrap().key, "m-after-fork");
    // The scratch file never survives a successful rename.
    let scratch = std::fs::read_dir(dir.path())
        .unwrap()
        .filter_map(|entry| entry.ok())
        .filter(|entry| entry.file_name().to_string_lossy().contains("tmp-"))
        .count();
    assert_eq!(
        scratch, 0,
        "a successful rewrite must leave no scratch file"
    );
}

#[test]
fn truncate_after_beyond_the_end_removes_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let log = log_with(&dir, 3);
    let file = dir.path().join("thread-1.jsonl");
    let before = std::fs::read(&file).unwrap();
    assert_eq!(log.truncate_after("thread-1", 99).unwrap(), 0);
    assert_eq!(
        std::fs::read(&file).unwrap(),
        before,
        "a no-op cut must not rewrite the log"
    );
    assert_eq!(log.read("thread-1").unwrap().len(), 3);
    // A thread with no log file at all is a no-op, not an error.
    assert_eq!(log.truncate_after("absent-thread", 4).unwrap(), 0);
}

#[test]
fn truncate_after_at_the_same_cut_is_idempotent() {
    let dir = tempfile::tempdir().unwrap();
    let log = log_with(&dir, 5);
    assert_eq!(log.truncate_after("thread-1", 3).unwrap(), 2);
    let file = dir.path().join("thread-1.jsonl");
    let settled = std::fs::read(&file).unwrap();
    assert_eq!(log.truncate_after("thread-1", 3).unwrap(), 0);
    assert_eq!(std::fs::read(&file).unwrap(), settled);
    assert_eq!(log.read("thread-1").unwrap().len(), 3);
}

#[test]
fn truncate_after_rejects_an_invalid_thread_id() {
    let dir = tempfile::tempdir().unwrap();
    let log = log_with(&dir, 2);
    assert!(matches!(
        log.truncate_after("bad/thread", 1),
        Err(ActorError::BadThreadId { .. })
    ));
    assert_eq!(log.read("thread-1").unwrap().len(), 2);
}

#[test]
fn truncate_after_on_a_corrupt_line_leaves_the_log_untouched() {
    let dir = tempfile::tempdir().unwrap();
    let log = log_with(&dir, 2);
    drop(log);
    let file = dir.path().join("thread-1.jsonl");
    let mut handle = std::fs::OpenOptions::new()
        .append(true)
        .open(&file)
        .unwrap();
    writeln!(handle, "{{").unwrap();
    drop(handle);
    let before = std::fs::read(&file).unwrap();
    let log = FileLog::open(dir.path()).unwrap();
    assert!(matches!(
        log.truncate_after("thread-1", 1),
        Err(ActorError::Schema(_))
    ));
    assert_eq!(std::fs::read(&file).unwrap(), before);
}

fn typed_fact(kind: &str, key: &str) -> NewFact {
    NewFact {
        kind: kind.into(),
        key: key.into(),
        payload: serde_json::json!({ "text": key }),
    }
}

#[test]
fn message_compaction_preserves_evidence_and_reopens_sequence_gaps() {
    let dir = tempfile::tempdir().unwrap();
    let log = FileLog::open(dir.path()).unwrap();
    for (kind, key) in [
        ("session.source", "source"),
        ("user.message", "old-user"),
        ("model.turn", "old-model"),
        ("tool.result", "old-tool"),
        ("verification.report", "proof"),
        ("compaction.done", "compaction"),
        ("goal.definition", "goal"),
        ("user.message", "after-compaction"),
    ] {
        log.append("thread-1", &[typed_fact(kind, key)], None)
            .unwrap();
    }
    let opened = log.read_opened("thread-1", false).unwrap().unwrap();
    let retained = compacted_prefix(&opened.facts).unwrap().unwrap();
    log.rewrite_compacted("thread-1", &opened, &retained)
        .unwrap();
    drop(opened);

    let facts = log.read("thread-1").unwrap();
    let keys = facts
        .iter()
        .map(|fact| fact.key.as_str())
        .collect::<Vec<_>>();
    assert_eq!(
        keys,
        [
            "source",
            "old-user",
            "old-model",
            "old-tool",
            "proof",
            "compaction",
            "goal",
            "after-compaction",
        ]
    );
    for key in ["old-user", "old-model", "old-tool"] {
        let fact = facts.iter().find(|fact| fact.key == key).unwrap();
        assert_eq!(fact.kind, "compaction.pruned");
        assert_eq!(fact.payload, serde_json::json!({}));
    }
    assert_eq!(
        facts.iter().map(|fact| fact.seq).collect::<Vec<_>>(),
        [1, 2, 3, 4, 5, 6, 7, 8]
    );
    let reopened = FileLog::open(dir.path()).unwrap();
    reopened
        .append("thread-1", &[user_fact("next", "next")], None)
        .unwrap();
    assert_eq!(reopened.read("thread-1").unwrap().last().unwrap().seq, 9);
}

#[test]
fn byte_limit_compacts_only_the_already_summarized_message_prefix() {
    let dir = tempfile::tempdir().unwrap();
    let log = FileLog::open(dir.path()).unwrap();
    log.append("thread-1", &[typed_fact("session.source", "source")], None)
        .unwrap();
    let blob = "x".repeat(1024 * 1024);
    for index in 0..14 {
        log.append(
            "thread-1",
            &[user_fact(&format!("old-{index}"), &blob)],
            None,
        )
        .unwrap();
    }
    for (kind, key) in [
        ("verification.report", "proof"),
        ("compaction.done", "compaction"),
        ("goal.definition", "goal"),
    ] {
        log.append("thread-1", &[typed_fact(kind, key)], None)
            .unwrap();
    }
    for index in 0..4 {
        log.append(
            "thread-1",
            &[user_fact(&format!("after-{index}"), &blob)],
            None,
        )
        .unwrap();
    }

    let facts = log.read("thread-1").unwrap();
    let keys = facts
        .iter()
        .map(|fact| fact.key.as_str())
        .collect::<Vec<_>>();
    for required in ["source", "proof", "compaction", "goal", "after-3"] {
        assert!(keys.contains(&required), "missing {required}: {keys:?}");
    }
    assert_eq!(
        facts.iter().find(|fact| fact.key == "old-0").unwrap().kind,
        "compaction.pruned"
    );
    assert_eq!(facts.last().unwrap().seq, 22);
    assert!(
        std::fs::metadata(dir.path().join("thread-1.jsonl"))
            .unwrap()
            .len()
            <= MAX_LOG_BYTES
    );
}

fn blob_fact(kind: &str, key: &str, bytes: usize) -> NewFact {
    NewFact {
        kind: kind.into(),
        key: key.into(),
        payload: serde_json::json!({ "text": "x".repeat(bytes) }),
    }
}

#[test]
fn byte_limit_prunes_prepared_tool_calls_and_superseded_summaries() {
    let dir = tempfile::tempdir().unwrap();
    let log = FileLog::open(dir.path()).unwrap();
    for round in 0..6 {
        for (kind, key) in [
            ("tool.prepared", format!("prepared-{round}")),
            ("compaction.done", format!("compaction-{round}")),
        ] {
            log.append("thread-1", &[blob_fact(kind, &key, 1024 * 1024)], None)
                .unwrap();
        }
    }
    for index in 0..12 {
        log.append(
            "thread-1",
            &[blob_fact(
                "tool.prepared",
                &format!("late-{index}"),
                1024 * 1024,
            )],
            None,
        )
        .unwrap();
    }
    let facts = log.read("thread-1").unwrap();
    let kind_of = |key: &str| {
        facts
            .iter()
            .find(|fact| fact.key == key)
            .unwrap()
            .kind
            .clone()
    };
    assert_eq!(kind_of("compaction-0"), "compaction.pruned");
    assert_eq!(kind_of("prepared-0"), "compaction.pruned");
    assert_eq!(kind_of("compaction-5"), "compaction.done");
    assert_eq!(kind_of("late-11"), "tool.prepared");
    assert_eq!(
        facts.iter().map(|fact| fact.seq).collect::<Vec<_>>(),
        (1..=facts.len() as u64).collect::<Vec<_>>()
    );
}

#[test]
fn byte_limit_uses_a_summary_arriving_with_the_append() {
    let dir = tempfile::tempdir().unwrap();
    let log = FileLog::open(dir.path()).unwrap();
    for index in 0..15 {
        log.append(
            "thread-1",
            &[blob_fact(
                "tool.result",
                &format!("result-{index}"),
                1024 * 1024,
            )],
            None,
        )
        .unwrap();
    }
    // The summary arrives with an append that needs room; pruning uses the
    // incoming compaction.done as the anchor over the already-written prefix.
    log.append(
        "thread-1",
        &[
            typed_fact("compaction.done", "compaction"),
            blob_fact("user.message", "after", 2 * 1024 * 1024),
        ],
        None,
    )
    .unwrap();
    let facts = log.read("thread-1").unwrap();
    assert_eq!(facts.last().unwrap().kind, "user.message");
    assert!(facts.iter().any(|fact| fact.kind == "compaction.done"));
    assert_eq!(facts[0].kind, "compaction.pruned");
}

#[test]
fn byte_limit_without_a_summary_fails_with_a_diagnostic_and_keeps_the_log() {
    let dir = tempfile::tempdir().unwrap();
    let log = FileLog::open(dir.path()).unwrap();
    for index in 0..15 {
        log.append(
            "thread-1",
            &[blob_fact(
                "tool.result",
                &format!("result-{index}"),
                1024 * 1024,
            )],
            None,
        )
        .unwrap();
    }
    let before = std::fs::read(dir.path().join("thread-1.jsonl")).unwrap();
    let error = log
        .append(
            "thread-1",
            &[blob_fact("tool.result", "overflow", 2 * 1024 * 1024)],
            None,
        )
        .unwrap_err();
    let ActorError::FactLogByteLimit { detail } = &error else {
        panic!("expected a typed byte-limit error");
    };
    assert!(detail.contains("largest kind: tool.result"), "{detail}");
    assert!(
        error
            .to_string()
            .starts_with("fact schema: fact log byte limit exceeded"),
        "{error}"
    );
    assert_eq!(
        std::fs::read(dir.path().join("thread-1.jsonl")).unwrap(),
        before
    );
}

#[test]
fn byte_limit_keeps_the_log_when_pruning_cannot_make_room() {
    let dir = tempfile::tempdir().unwrap();
    let log = FileLog::open(dir.path()).unwrap();
    log.append(
        "thread-1",
        &[typed_fact("compaction.done", "compaction")],
        None,
    )
    .unwrap();
    for index in 0..15 {
        log.append(
            "thread-1",
            &[blob_fact(
                "goal.definition",
                &format!("goal-{index}"),
                1024 * 1024,
            )],
            None,
        )
        .unwrap();
    }
    log.append(
        "thread-1",
        &[blob_fact("goal.definition", "goal-last", 900 * 1024)],
        None,
    )
    .unwrap();
    let before = std::fs::read(dir.path().join("thread-1.jsonl")).unwrap();
    assert!(log
        .append(
            "thread-1",
            &[blob_fact("user.message", "next", 200 * 1024)],
            None
        )
        .is_err());
    assert_eq!(
        std::fs::read(dir.path().join("thread-1.jsonl")).unwrap(),
        before
    );
}

#[test]
fn rewind_cannot_cut_into_compacted_history() {
    let dir = tempfile::tempdir().unwrap();
    let log = FileLog::open(dir.path()).unwrap();
    for (kind, key) in [
        ("user.message", "old-user"),
        ("compaction.done", "compaction"),
        ("user.message", "after"),
    ] {
        log.append("thread-1", &[typed_fact(kind, key)], None)
            .unwrap();
    }
    let opened = log.read_opened("thread-1", false).unwrap().unwrap();
    let retained = compacted_prefix(&opened.facts).unwrap().unwrap();
    log.rewrite_compacted("thread-1", &opened, &retained)
        .unwrap();
    drop(opened);
    assert!(log.truncate_after("thread-1", 1).is_err());
    assert_eq!(log.truncate_after("thread-1", 2).unwrap(), 1);
}

#[test]
fn empty_mid_file_line_refuses_the_whole_read() {
    let dir = tempfile::tempdir().unwrap();
    let log = log_with(&dir, 2);
    drop(log);
    let file = dir.path().join("thread-1.jsonl");
    let mut body = std::fs::read_to_string(&file).unwrap();
    // Insert a blank separator between the two records (E2).
    let nl = body.find('\n').expect("first record");
    body.insert(nl + 1, '\n');
    std::fs::write(&file, body.as_bytes()).unwrap();
    let log = FileLog::open(dir.path()).unwrap();
    let err = log.read("thread-1").expect_err("blank mid-file line");
    assert!(
        matches!(err, ActorError::Schema(ref message) if message.contains("empty line")),
        "unexpected error: {err:?}"
    );
}

#[test]
fn multi_tool_batch_confirmation_denial_keeps_tool_history_valid() {
    use crate::coding::{recorded_tool_calls, ModelDecision, ToolCall};
    let dir = tempfile::tempdir().unwrap();
    let log = FileLog::open(dir.path()).unwrap();
    let c0 = ToolCall {
        id: "call-0".into(),
        name: "bash".into(),
        args: serde_json::json!({"command": "rm -rf foo"}),
        needs_confirmation: true,
        text: None,
        reasoning: None,
    };
    let c1 = ToolCall {
        id: "call-1".into(),
        name: "read".into(),
        args: serde_json::json!({"path": "README.md"}),
        needs_confirmation: false,
        text: None,
        reasoning: None,
    };
    log.append(
        "thread-1",
        &[
            NewFact {
                kind: "user.message".into(),
                key: "u1".into(),
                payload: serde_json::json!({"text": "run batch"}),
            },
            NewFact {
                kind: "model.turn".into(),
                key: "m1".into(),
                payload: serde_json::to_value(ModelDecision::Tool {
                    call: c0.clone(),
                    also: vec![c1.clone()],
                })
                .unwrap(),
            },
            NewFact {
                kind: "confirmation.answered".into(),
                key: "confirm-0".into(),
                payload: serde_json::json!({"tool_call_id": "call-0", "approved": false}),
            },
            NewFact {
                kind: "tool.result".into(),
                key: "tool-result:1:1:call-1".into(),
                payload: serde_json::json!({"toolCallId": "call-1", "ok": true, "output": "ok"}),
            },
        ],
        None,
    )
    .unwrap();
    let facts = log.read("thread-1").unwrap();
    let calls = recorded_tool_calls(&facts).expect("denied batch item must not break tool history");
    assert_eq!(calls.len(), 2);
    assert_eq!(calls[0].1.id, "call-0");
    assert_eq!(calls[1].1.id, "call-1");
}

#[test]
fn owner_epoch_fencing_rejects_stale_writer_handles() {
    let dir = tempfile::tempdir().unwrap();
    let shared = FileLog::open(dir.path()).unwrap();
    let epoch0 = shared.owner_epoch("thread-1");
    let old_writer = shared.with_owner_epoch("thread-1", epoch0).unwrap();
    assert!(shared.same_log_instance(&old_writer));
    old_writer
        .append("thread-1", &[typed_fact("user.message", "u0")], None)
        .unwrap();

    let epoch1 = shared.advance_owner_epoch("thread-1");
    assert_eq!(epoch1, epoch0 + 1);
    assert!(!old_writer.is_current_owner_epoch("thread-1"));
    let err = old_writer
        .append("thread-1", &[typed_fact("user.message", "u-stale")], None)
        .unwrap_err();
    assert_eq!(
        err,
        ActorError::StaleOwnerEpoch {
            actual: epoch0,
            active: epoch1,
        }
    );
    let new_writer = shared.with_owner_epoch("thread-1", epoch1).unwrap();
    new_writer
        .append("thread-1", &[typed_fact("user.message", "u1")], None)
        .unwrap();
    assert_eq!(shared.read("thread-1").unwrap().len(), 2);
}

#[test]
fn compacted_prefix_prunes_settled_background_and_protects_post_anchor_child() {
    let dir = tempfile::tempdir().unwrap();
    let log = FileLog::open(dir.path()).unwrap();
    log.append(
        "thread-1",
        &[
            NewFact {
                kind: "tool.result".into(),
                key: "spawn-settled".into(),
                payload: serde_json::json!({
                    "ok": true,
                    "output": "started",
                    "receipt": {
                        "effects": {
                            "unresolved_external_operations": ["workspace-child:bg-old"]
                        }
                    }
                }),
            },
            NewFact {
                kind: "background.output".into(),
                key: "bg-old-exit".into(),
                payload: serde_json::json!({"event": "exited", "workspace_child": "bg-old"}),
            },
            NewFact {
                kind: "tool.result".into(),
                key: "spawn-live".into(),
                payload: serde_json::json!({
                    "ok": true,
                    "output": "started",
                    "receipt": {
                        "effects": {
                            "unresolved_external_operations": ["workspace-child:bg-live"]
                        }
                    }
                }),
            },
            typed_fact("compaction.done", "anchor"),
            NewFact {
                kind: "background.output".into(),
                key: "bg-live-exit".into(),
                payload: serde_json::json!({"event": "exited", "workspace_child": "bg-live"}),
            },
        ],
        None,
    )
    .unwrap();
    let facts = log.read("thread-1").unwrap();
    let retained = compacted_prefix(&facts).unwrap().unwrap();
    let kind_of = |key: &str| {
        retained
            .iter()
            .find(|fact| fact.key == key)
            .unwrap()
            .kind
            .clone()
    };
    assert_eq!(kind_of("spawn-settled"), "compaction.pruned");
    assert_eq!(kind_of("bg-old-exit"), "compaction.pruned");
    assert_eq!(kind_of("spawn-live"), "tool.result");
    assert_eq!(kind_of("bg-live-exit"), "background.output");
}

#[test]
fn recover_torn_tail_truncates_only_incomplete_final_line() {
    let dir = tempfile::tempdir().unwrap();
    let log = FileLog::open(dir.path()).unwrap();
    log.append("thread-1", &[typed_fact("user.message", "k1")], None)
        .unwrap();
    let path = dir.path().join("thread-1.jsonl");
    let mut bytes = std::fs::read(&path).unwrap();
    bytes.extend_from_slice(b"{\"seq\":2,\"kind\":\"partial");
    std::fs::write(&path, &bytes).unwrap();

    // Normal read stays fail-closed.
    assert!(log.read("thread-1").is_err());
    // Explicit recovery truncates the torn tail and restores readability.
    assert!(log.recover_torn_tail("thread-1").unwrap());
    assert!(!log.recover_torn_tail("thread-1").unwrap());
    let facts = log.read("thread-1").unwrap();
    assert_eq!(facts.len(), 1);
    assert_eq!(facts[0].key, "k1");

    // Mid-file corruption must still be refused without modifying disk.
    let corrupt = b"not-json\n{\"seq\":2,\"partial";
    std::fs::write(&path, corrupt).unwrap();
    assert!(log.recover_torn_tail("thread-1").is_err());
    assert_eq!(std::fs::read(&path).unwrap(), corrupt);
}

#[test]
fn compacted_prefix_protects_still_live_pre_anchor_workspace_child_and_without_owner_epoch_survives_bump(
) {
    let dir = tempfile::tempdir().unwrap();
    let log = FileLog::open(dir.path()).unwrap();
    log.append(
        "thread-1",
        &[
            typed_fact("user.message", "prunable-old-msg"),
            NewFact {
                kind: "tool.result".into(),
                key: "spawn-still-running".into(),
                payload: serde_json::json!({
                    "ok": true,
                    "output": "started",
                    "receipt": {
                        "effects": {
                            "unresolved_external_operations": ["workspace-child:bg-running"]
                        }
                    }
                }),
            },
            typed_fact("compaction.done", "anchor"),
        ],
        None,
    )
    .unwrap();
    let facts = log.read("thread-1").unwrap();
    let retained = compacted_prefix(&facts).unwrap().unwrap();
    assert_eq!(
        retained
            .iter()
            .find(|fact| fact.key == "prunable-old-msg")
            .unwrap()
            .kind,
        "compaction.pruned",
        "ordinary pre-anchor message should compact"
    );
    assert_eq!(
        retained
            .iter()
            .find(|fact| fact.key == "spawn-still-running")
            .unwrap()
            .kind,
        "tool.result",
        "pre-anchor spawn with no exit fact must remain unpruned"
    );

    let old_epoch = log.owner_epoch("thread-1");
    let pinned = log.with_owner_epoch("thread-1", old_epoch).unwrap();
    let unpinned = pinned.without_owner_epoch().unwrap();
    log.advance_owner_epoch("thread-1");
    assert!(matches!(
        pinned.append("thread-1", &[typed_fact("user.message", "late-turn")], None),
        Err(ActorError::StaleOwnerEpoch { .. })
    ));
    unpinned
        .append(
            "thread-1",
            &[typed_fact("background.output", "bg-exit")],
            None,
        )
        .expect("unpinned session-owned handle must survive turn owner epoch bump");
}

#[cfg(unix)]
#[test]
fn unlinked_fact_log_directory_fails_closed_with_fact_store_unavailable() {
    let parent = tempfile::tempdir().unwrap();
    let log_dir = parent.path().join("effect-log");
    let log = FileLog::open(&log_dir).unwrap();
    log.append("thread-1", &[typed_fact("user.message", "u1")], None)
        .unwrap();

    // Simulate an external cleanup deleting the state root mid-run (#404).
    std::fs::remove_dir_all(&log_dir).unwrap();

    assert!(
        matches!(
            log.read("thread-1"),
            Err(ActorError::FactStoreUnavailable { .. })
        ),
        "read must fail closed instead of pretending the log is empty"
    );
    assert!(matches!(
        log.read_freeze("thread-1"),
        Err(ActorError::FactStoreUnavailable { .. })
    ));
    assert!(matches!(
        log.append("thread-1", &[typed_fact("user.message", "u2")], None),
        Err(ActorError::FactStoreUnavailable { .. })
    ));
    assert!(matches!(
        log.try_writer_fence(),
        Err(ActorError::FactStoreUnavailable { .. })
    ));
    assert!(matches!(
        log.try_run_owner("thread-1"),
        Err(ActorError::FactStoreUnavailable { .. })
    ));
    assert!(matches!(
        log.truncate_after("thread-1", 0),
        Err(ActorError::FactStoreUnavailable { .. })
    ));
}

#[test]
fn serial_sync_and_read_preserve_each_committed_generation() {
    let dir = tempfile::tempdir().unwrap();
    let log = FileLog::open(dir.path()).unwrap();
    let _writer = log.try_writer_fence().unwrap();
    for seq in 1..=128 {
        let key = format!("m-{seq}");
        log.append("thread", &[user_fact(&key, "note")], None)
            .unwrap();
        let facts = log.read("thread").unwrap();
        assert_eq!(facts.len(), seq);
        assert_eq!(facts.last().unwrap().key, key);
    }
}

#[test]
fn generation_errors_identify_changed_metadata_without_log_content() {
    for change in ["append", "truncate", "replace", "mtime"] {
        let dir = tempfile::tempdir().unwrap();
        let log = log_with(&dir, 1);
        let opened = log.read_opened("thread-1", false).unwrap().unwrap();
        let path = dir.path().join("thread-1.jsonl");
        let file = std::fs::OpenOptions::new().write(true).open(&path).unwrap();
        let field = match change {
            "append" => {
                file.set_len(opened.metadata.len() + 1).unwrap();
                "len"
            }
            "truncate" => {
                file.set_len(0).unwrap();
                "len"
            }
            "replace" => {
                std::fs::rename(&path, dir.path().join("old")).unwrap();
                std::fs::copy(dir.path().join("old"), &path).unwrap();
                "ino"
            }
            _ => {
                file.set_modified(
                    std::time::SystemTime::UNIX_EPOCH
                        + std::time::Duration::from_secs(1_700_000_000),
                )
                .unwrap();
                "mtime"
            }
        };
        let error = log
            .check_current("thread-1", &opened)
            .unwrap_err()
            .to_string();
        assert!(
            error.contains("jsonl") && error.contains("before_write"),
            "{error}"
        );
        assert!(error.contains(&format!("{field}=")), "{error}");
        assert!(!error.contains("thread-1") && !error.contains("note 1"));
    }
}
