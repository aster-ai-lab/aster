use super::*;
use crate::fact_control::thread_for_session;
use crate::permissions::{
    InteractiveApprovalMode, InteractiveToolGuardrail, PermissionChecker, PermissionDecision,
};
use crate::tools::builtin::scope::{ScopeCloseTool, ScopeNextTool, ScopeOpenTool};
use crate::tools::{Tool, ToolContext};
use aster_effect::{FileLog, LogStore, NewFact};
use std::sync::Arc;

fn make_fact(seq: u64, kind: &str, key: &str, payload: serde_json::Value) -> Fact {
    Fact {
        seq,
        kind: kind.to_string(),
        key: key.to_string(),
        cause: None,
        payload,
    }
}

#[test]
fn smt_mirror_predicates_match_formal_invariants() {
    // Plan mode (1) is strictly read-only for all ops.
    for depth in 0..=8 {
        for op in 0..=2 {
            assert!(!scope_transition_allowed(MODE_PLAN, depth, op, false));
            assert!(!scope_transition_allowed(MODE_PLAN, depth, op, true));
        }
    }
    // Bounded depth: open allowed for 0..7, denied at 8.
    assert!(scope_transition_allowed(MODE_DEFAULT, 0, OP_OPEN, false));
    assert!(scope_transition_allowed(MODE_DEFAULT, 7, OP_OPEN, false));
    assert!(!scope_transition_allowed(MODE_DEFAULT, 8, OP_OPEN, false));

    // Close / Next require depth > 0 and !has_unresolved_unsafe.
    assert!(!scope_transition_allowed(MODE_DEFAULT, 0, OP_CLOSE, false));
    assert!(!scope_transition_allowed(MODE_DEFAULT, 0, OP_NEXT, false));
    assert!(scope_transition_allowed(MODE_DEFAULT, 1, OP_CLOSE, false));
    assert!(scope_transition_allowed(MODE_DEFAULT, 1, OP_NEXT, false));
    assert!(!scope_transition_allowed(MODE_DEFAULT, 1, OP_CLOSE, true));
    assert!(!scope_transition_allowed(MODE_DEFAULT, 1, OP_NEXT, true));

    // Prefix safety.
    assert!(scope_prefix_safe(0, 0));
    assert!(scope_prefix_safe(4, 4));
    assert!(scope_prefix_safe(4, 7));
    assert!(!scope_prefix_safe(4, 3));
    assert!(!scope_prefix_safe(-1, 0));

    // Pressure tiers.
    assert_eq!(scope_pressure_tier(0, 1000), 0);
    assert_eq!(scope_pressure_tier(249, 1000), 0);
    assert_eq!(scope_pressure_tier(250, 1000), 1);
    assert_eq!(scope_pressure_tier(499, 1000), 1);
    assert_eq!(scope_pressure_tier(500, 1000), 2);
    assert_eq!(scope_pressure_tier(1000, 1000), 2);
    assert_eq!(scope_pressure_tier(100, 0), 0);
}

#[test]
fn lifo_compile_preserves_left_prefix_sha256_and_binds_kernel_facts() {
    let digest_s1 = compute_effect_digest("s_1", &["src/config.rs".to_string()], &[]);
    assert!(digest_s1.starts_with("sha256:"));
    assert_eq!(compute_effect_digest("s_1", &[], &[]), "");

    let facts = vec![
        make_fact(
            1,
            "user.message",
            "u1",
            serde_json::json!({"text": "Fix config parser"}),
        ),
        make_fact(
            2,
            SCOPE_OPEN_FACT_KIND,
            "scope-open:s_1",
            serde_json::to_value(ScopeOpenV1 {
                schema: SCOPE_OPEN_SCHEMA.to_string(),
                scope_id: "s_1".to_string(),
                parent_id: "root".to_string(),
                depth: 1,
                summary: "Inspect config.rs".to_string(),
                open_seq: 2,
            })
            .unwrap(),
        ),
        make_fact(
            3,
            "model.turn",
            "m1",
            serde_json::json!({"kind": "text", "text": "reading"}),
        ),
        make_fact(
            4,
            "tool.result",
            "r1",
            serde_json::json!({"output": "file content"}),
        ),
        make_fact(
            5,
            SCOPE_CLOSE_FACT_KIND,
            "scope-close:s_1",
            serde_json::to_value(ScopeCloseV1 {
                schema: SCOPE_CLOSE_SCHEMA.to_string(),
                scope_id: "s_1".to_string(),
                memory: "Found missing lower bound check in parse_limit".to_string(),
                effect_digest: digest_s1.clone(),
                changed_paths: vec!["src/config.rs".to_string()],
                failed_receipts: Vec::new(),
                verified: true,
                node_tokens: 1200,
            })
            .unwrap(),
        ),
    ];

    let messages_step1 = vec![
        Message::user("Fix config parser"),
        Message::assistant("calling scope_open"),
        Message::user("scope s_1 opened"),
        Message::assistant("reading file"),
        Message::user("file content"),
    ];
    let seqs_step1 = vec![1, 2, 3, 4, 5];

    let proj1 = fold_scope_tree(&facts);
    let plan1 = compile_lifo_messages(&messages_step1, &seqs_step1, &proj1, 128_000);
    assert_eq!(plan1.folded_scopes, vec!["s_1".to_string()]);
    // Original 5 messages folded to: [user("Fix config parser"), assistant(Scope s_1), user(Kernel Facts)]
    assert_eq!(plan1.messages.len(), 3);
    assert!(plan1.messages[1]
        .text()
        .contains("[Scope s_1 closed: Inspect config.rs]"));
    assert!(plan1.messages[2].text().contains(&digest_s1));
    assert!(plan1.messages[2].text().contains("src/config.rs"));

    // Now open s_2 and append more noisy turns to the right: prefix_sha256 MUST stay byte-identical!
    let mut facts_step2 = facts.clone();
    facts_step2.push(make_fact(
        6,
        SCOPE_OPEN_FACT_KIND,
        "scope-open:s_2",
        serde_json::to_value(ScopeOpenV1 {
            schema: SCOPE_OPEN_SCHEMA.to_string(),
            scope_id: "s_2".to_string(),
            parent_id: "root".to_string(),
            depth: 1,
            summary: "Add unit test".to_string(),
            open_seq: 6,
        })
        .unwrap(),
    ));
    let mut messages_step2 = messages_step1.clone();
    messages_step2.push(Message::assistant("opening s_2"));
    messages_step2.push(Message::user("tool output inside s_2"));
    let seqs_step2 = vec![1, 2, 3, 4, 5, 6, 7];

    let proj2 = fold_scope_tree(&facts_step2);
    let plan2 = compile_lifo_messages(&messages_step2, &seqs_step2, &proj2, 128_000);
    assert_eq!(plan2.active_scope_id.as_deref(), Some("s_2"));
    assert_eq!(plan2.prefix_boundary_index, 3);
    assert_eq!(
        plan1.prefix_sha256, plan2.prefix_sha256,
        "LIFO right-edge execution must keep the left compiled prefix SHA-256 byte-identical"
    );
    assert_eq!(
        messages_prefix_sha256(&plan2.messages[..3]),
        messages_prefix_sha256(&plan1.messages[..3])
    );
}

#[test]
fn compact_barrier_preserves_active_lineage_across_compaction() {
    let facts = vec![
        make_fact(
            1,
            SCOPE_OPEN_FACT_KIND,
            "scope-open:s_1",
            serde_json::to_value(ScopeOpenV1 {
                schema: SCOPE_OPEN_SCHEMA.to_string(),
                scope_id: "s_1".to_string(),
                parent_id: "root".to_string(),
                depth: 1,
                summary: "Parent refactor".to_string(),
                open_seq: 1,
            })
            .unwrap(),
        ),
        make_fact(
            2,
            SCOPE_OPEN_FACT_KIND,
            "scope-open:s_2",
            serde_json::to_value(ScopeOpenV1 {
                schema: SCOPE_OPEN_SCHEMA.to_string(),
                scope_id: "s_2".to_string(),
                parent_id: "s_1".to_string(),
                depth: 2,
                summary: "Leaf helper".to_string(),
                open_seq: 2,
            })
            .unwrap(),
        ),
    ];
    let barrier = build_compact_barrier(&facts, 2).expect("active stack produces barrier");
    assert_eq!(barrier.active_stack.len(), 2);
    assert_eq!(barrier.active_stack[0].scope_id, "s_1");
    assert_eq!(barrier.active_stack[1].scope_id, "s_2");

    // Replaying from a compaction.done carrying only the barrier restores lineage!
    let compacted_facts = vec![make_fact(
        10,
        "compaction.done",
        "compaction:1",
        serde_json::json!({
            "summary": "Compacted history",
            "barrier": barrier,
        }),
    )];
    let restored = fold_scope_tree(&compacted_facts);
    assert_eq!(
        restored.active_stack,
        vec!["s_1".to_string(), "s_2".to_string()]
    );
    assert_eq!(restored.active_depth(), 2);
    assert_eq!(restored.next_scope_id(), "s_3");
    let section =
        render_barrier_lineage_section(&build_compact_barrier(&compacted_facts, 10).unwrap());
    assert!(section.contains("## Active Scope Lineage"));
    assert!(section.contains("s_1"));
    assert!(section.contains("s_2"));
}

#[test]
fn pressure_hint_only_mutates_latest_tool_result_not_prefix() {
    let mut messages = vec![
        Message::user("Investigate repository"),
        Message::assistant("Running inspection"),
        Message::tool_result("c1", "first tool output", false),
        Message::assistant("Next step"),
        Message::tool_result("c2", "second tool output", false),
    ];
    let prefix_before = messages_prefix_sha256(&messages[..4]);
    let cost = NodeContextCost {
        scope_id: "s_1".to_string(),
        node_tokens: 40_000,
        window_tokens: 100_000,
        percent: 40,
        tier: ScopePressureTier::Advisory,
    };
    apply_scope_pressure_hint(&mut messages, &cost);
    let prefix_after = messages_prefix_sha256(&messages[..4]);
    assert_eq!(
        prefix_before, prefix_after,
        "left prefix must stay byte-identical"
    );
    let msg4 = serde_json::to_string(&messages[4]).unwrap();
    let msg2 = serde_json::to_string(&messages[2]).unwrap();
    assert!(msg4.contains("[scope pressure: advisory]"), "{msg4}");
    assert!(!msg2.contains("[scope pressure:"), "{msg2}");
}

#[tokio::test]
async fn scope_tools_fail_closed_on_unresolved_unsafe_and_plan_mode() {
    let temp = tempfile::tempdir().unwrap();
    let log = Arc::new(FileLog::open(temp.path()).unwrap());
    let mut ctx = ToolContext::new(temp.path().to_path_buf());
    ctx.session_id = Some("sess-scope-1".to_string());
    ctx.fact_log = Some(Arc::clone(&log));

    // Plan mode denies scope_open via InteractiveToolGuardrail AND via tool itself.
    let plan_guard = InteractiveToolGuardrail::new(InteractiveApprovalMode::Plan);
    assert_eq!(
        plan_guard.check("scope_open", &serde_json::json!({})),
        PermissionDecision::Deny
    );
    assert_eq!(
        plan_guard.check("scope_close", &serde_json::json!({})),
        PermissionDecision::Deny
    );
    assert_eq!(
        plan_guard.check("scope_next", &serde_json::json!({})),
        PermissionDecision::Deny
    );

    let mut plan_ctx = ctx.clone();
    plan_ctx.run_permission_checker = Some(Arc::new(plan_guard));
    let denied = ScopeOpenTool
        .execute(&serde_json::json!({"summary": "Try in plan"}), &plan_ctx)
        .await
        .unwrap();
    assert!(!denied.success);
    assert!(denied.content.contains("Plan mode"));

    // Open s_1 in default mode.
    let opened = ScopeOpenTool
        .execute(&serde_json::json!({"summary": "修复中文路径解析"}), &ctx)
        .await
        .unwrap();
    assert!(opened.success, "{}", opened.content);
    assert_eq!(opened.metadata.as_ref().unwrap()["scope_id"], "s_1");

    // Inject a genuine turn (user.message + model.turn + tool.prepared) with an unresolved
    // non-replayable invocation into the fact log.
    let thread = thread_for_session("sess-scope-1");
    let bash_args = serde_json::json!({"command": "touch a"});
    let identity = aster_effect::ToolInvocationIdentityV1 {
        turn: 1,
        cycle: 0,
        tool_call_id: "call-unsafe-1".to_string(),
        batch_index: 0,
        admission: None,
    };
    let args_digest = aster_effect::tool_args_digest(&bash_args).unwrap();
    let prepared = aster_effect::ToolPreparedV1 {
        schema: aster_effect::TOOL_PREPARED_SCHEMA.to_string(),
        identity: identity.clone(),
        tool_name: "bash".to_string(),
        original_args_digest: args_digest.clone(),
        effective_args_digest: args_digest,
        recovery: aster_effect::ToolRecoveryPolicy::NeverReplay,
        baseline: None,
    };
    let prep_key = identity.key().unwrap();
    log.append(
        &thread,
        &[
            aster_effect::message_fact("u-1", "Run touch a"),
            NewFact {
                kind: "model.turn".to_string(),
                key: "model:1:0".to_string(),
                payload: serde_json::to_value(aster_effect::ModelDecision::Tool {
                    call: aster_effect::ToolCall {
                        id: "call-unsafe-1".to_string(),
                        name: "bash".to_string(),
                        args: bash_args,
                        needs_confirmation: false,
                        text: None,
                        reasoning: None,
                    },
                    also: Vec::new(),
                })
                .unwrap(),
            },
            NewFact {
                kind: "tool.prepared".to_string(),
                key: format!("tool-prepared:{prep_key}"),
                payload: serde_json::json!({ "prepared": prepared }),
            },
        ],
        None,
    )
    .unwrap();

    // Fail-closed: closing or advancing MUST be refused while unsafe debt is unresolved!
    let refused_close = ScopeCloseTool
        .execute(&serde_json::json!({"memory": "trying to hide debt"}), &ctx)
        .await
        .unwrap();
    assert!(!refused_close.success);
    assert!(refused_close.content.contains("unresolved non-replayable"));

    let refused_next = ScopeNextTool
        .execute(
            &serde_json::json!({"memory": "trying to skip debt", "summary": "next"}),
            &ctx,
        )
        .await
        .unwrap();
    assert!(!refused_next.success);
    assert!(refused_next.content.contains("unresolved non-replayable"));

    // Reconcile the obligation via the real host-authorized reconciliation contract!
    let writer = log.try_writer_fence().unwrap();
    let ws_digest = format!("sha256:{}", "0".repeat(64));
    let report = crate::fact_control::append_effect_reconciled(
        log.as_ref(),
        &writer,
        "sess-scope-1",
        ws_digest,
        1_700_000_000_123,
    )
    .unwrap();
    assert!(!report.already_clear);
    assert_eq!(report.reconciled_obligations.len(), 1);
    drop(writer);

    let advanced = ScopeNextTool
        .execute(
            &serde_json::json!({"memory": "Reconciled cleanly", "summary": "Run tests"}),
            &ctx,
        )
        .await
        .unwrap();
    assert!(advanced.success, "{}", advanced.content);
    assert_eq!(
        advanced.metadata.as_ref().unwrap()["closed_scope_id"],
        "s_1"
    );
    assert_eq!(
        advanced.metadata.as_ref().unwrap()["opened_scope_id"],
        "s_2"
    );

    // Closing s_2 settles the stack back to root.
    let closed = ScopeCloseTool
        .execute(&serde_json::json!({"memory": "All tests green"}), &ctx)
        .await
        .unwrap();
    assert!(closed.success, "{}", closed.content);

    let facts = log.read(&thread).unwrap();
    let final_proj = fold_scope_tree(&facts);
    assert_eq!(final_proj.active_depth(), 0);
    assert_eq!(final_proj.nodes.len(), 2);
    assert_eq!(final_proj.nodes[0].status, ScopeNodeStatus::Closed);
    assert_eq!(final_proj.nodes[1].status, ScopeNodeStatus::Closed);
}

#[test]
fn prefix_fork_compiles_parent_lifo_prefix_identically() {
    let digest = compute_effect_digest("s_1", &["src/lib.rs".to_string()], &[]);
    let facts = vec![
        make_fact(
            1,
            "user.message",
            "u1",
            serde_json::json!({"text": "Investigate crate"}),
        ),
        make_fact(
            2,
            SCOPE_OPEN_FACT_KIND,
            "scope-open:s_1",
            serde_json::to_value(ScopeOpenV1 {
                schema: SCOPE_OPEN_SCHEMA.to_string(),
                scope_id: "s_1".to_string(),
                parent_id: "root".to_string(),
                depth: 1,
                summary: "Explore src/lib.rs".to_string(),
                open_seq: 2,
            })
            .unwrap(),
        ),
        make_fact(
            3,
            "model.turn",
            "m1",
            serde_json::json!({"kind": "text", "text": "reading lib.rs"}),
        ),
        make_fact(
            4,
            SCOPE_CLOSE_FACT_KIND,
            "scope-close:s_1",
            serde_json::to_value(ScopeCloseV1 {
                schema: SCOPE_CLOSE_SCHEMA.to_string(),
                scope_id: "s_1".to_string(),
                memory: "Mapped entry points".to_string(),
                effect_digest: digest.clone(),
                changed_paths: vec!["src/lib.rs".to_string()],
                failed_receipts: Vec::new(),
                verified: true,
                node_tokens: 400,
            })
            .unwrap(),
        ),
    ];
    let plan = compile_parent_prefix_from_facts(&facts, 128_000);
    assert_eq!(plan.folded_scopes, vec!["s_1".to_string()]);
    assert!(plan
        .messages
        .iter()
        .any(|m| m.text().contains("Mapped entry points")));
    assert!(plan.messages.iter().any(|m| m.text().contains(&digest)));
    assert!(plan.prefix_sha256.starts_with("sha256:"));
}

#[test]
fn lifo_fold_snaps_tool_use_and_tool_result_pairs_without_orphans() {
    let facts = vec![
        make_fact(
            1,
            "user.message",
            "u1",
            serde_json::json!({"text": "Run task"}),
        ),
        make_fact(
            4,
            SCOPE_OPEN_FACT_KIND,
            "scope-open:s_1",
            serde_json::to_value(ScopeOpenV1 {
                schema: SCOPE_OPEN_SCHEMA.to_string(),
                scope_id: "s_1".to_string(),
                parent_id: "root".to_string(),
                depth: 1,
                summary: "Diag".to_string(),
                open_seq: 4,
            })
            .unwrap(),
        ),
        make_fact(
            11,
            SCOPE_CLOSE_FACT_KIND,
            "scope-close:s_1",
            serde_json::to_value(ScopeCloseV1 {
                schema: SCOPE_CLOSE_SCHEMA.to_string(),
                scope_id: "s_1".to_string(),
                memory: "Done diag".to_string(),
                effect_digest: String::new(),
                changed_paths: Vec::new(),
                failed_receipts: Vec::new(),
                verified: true,
                node_tokens: 100,
            })
            .unwrap(),
        ),
    ];
    let assistant_call = |id: &str, name: &str| Message {
        role: "assistant".to_string(),
        content: vec![ContentBlock::ToolUse {
            id: id.to_string(),
            name: name.to_string(),
            input: serde_json::json!({}),
        }],
        reasoning_content: None,
        transcript_text: None,
        transcript_visibility: Default::default(),
    };
    let messages = vec![
        Message::user("Run task"),
        assistant_call("c1", "scope_open"),
        Message::tool_result("c1", "Scope s_1 opened", false),
        assistant_call("c2", "read"),
        Message::tool_result("c2", "file body", false),
        assistant_call("c3", "scope_close"),
        Message::tool_result("c3", "Scope s_1 closed", false),
    ];
    let seqs = vec![1, 2, 5, 6, 8, 9, 12];
    let proj = fold_scope_tree(&facts);
    let plan = compile_lifo_messages(&messages, &seqs, &proj, 128_000);
    assert_eq!(plan.messages.len(), 3);
    assert_eq!(plan.messages[0].role, "user");
    assert_eq!(plan.messages[1].role, "assistant");
    assert_eq!(plan.messages[2].role, "user");
    // Zero orphaned ToolUse or ToolResult blocks anywhere in the compiled request!
    for msg in &plan.messages {
        for block in &msg.content {
            assert!(
                !matches!(
                    block,
                    ContentBlock::ToolUse { .. } | ContentBlock::ToolResult { .. }
                ),
                "orphaned tool block leaked across scope fold: {block:?}"
            );
        }
    }
}
