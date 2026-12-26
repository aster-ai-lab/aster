#![cfg(test)]

use super::*;
use aster_effect::{
    Fact, ToolFileIdentityV1, ToolFileKind, ToolInvocationIdentityV1, ToolPathChangeV1,
};
use serde_json::json;

mod argument_validation;
mod cache_proof;
mod cache_provenance;
mod convergence_preparation;
mod event_cancellation;
mod execution_availability;
mod heredoc_approval;
mod native_artifact_scope;
mod novel_information;
mod permission_diagnostics;
mod pre_spawn;
mod progress;
mod readonly_effect;
mod refusal_cycle;
mod resilience;
mod tool_budget;
mod tool_budget_cancel;
mod workspace_boundary;

fn preparation(id: &str) -> ToolPreparedV1 {
    let digest = aster_effect::tool_args_digest(&json!({"command":"write"})).unwrap();
    ToolPreparedV1 {
        schema: TOOL_PREPARED_SCHEMA.into(),
        identity: ToolInvocationIdentityV1 {
            turn: 1,
            cycle: 0,
            tool_call_id: id.into(),
            batch_index: 0,
            admission: None,
        },
        tool_name: "bash".into(),
        original_args_digest: digest.clone(),
        effective_args_digest: digest,
        recovery: ToolRecoveryPolicy::NeverReplay,
        baseline: None,
    }
}

fn fact(kind: &str, key: &str, payload: serde_json::Value) -> Fact {
    Fact {
        seq: 1,
        kind: kind.into(),
        key: key.into(),
        cause: None,
        payload,
    }
}

fn prepared_fact(prepared: &ToolPreparedV1) -> Fact {
    fact("tool.prepared", "prepared", json!({"prepared":prepared}))
}

fn result(prepared: &ToolPreparedV1, outcome: ToolExecutionOutcome) -> ToolExecutionResultV1 {
    ToolExecutionResultV1 {
        schema: TOOL_RESULT_SCHEMA.into(),
        identity: prepared.identity.clone(),
        prepared_digest: prepared.digest().unwrap(),
        outcome,
        exit_code: Some(7),
        output: json!("failed after writing"),
        effects: ToolEffectObservationV1::complete(vec![ToolPathChangeV1 {
            path: "changed.txt".into(),
            before: None,
            after: ToolFileIdentityV1 {
                kind: ToolFileKind::File,
                content_digest: Some(format!(
                    "sha256:{}",
                    crate::content_digest::sha256_hex("actual bytes")
                )),
                mode: Some(0o644),
            },
        }]),
    }
}

fn result_fact(result: &ToolExecutionResultV1) -> Fact {
    fact(
        "tool.result",
        "result",
        json!({"receipt":result,"toolCallId":result.identity.tool_call_id,"ok":false,"output":"failed after writing"}),
    )
}

#[test]
fn workspace_change_proof_requires_owned_complete_before_and_after_evidence() {
    let owner = ToolAdmissionIdentityV1 {
        run_id: "current-run".into(),
        thread_id: "current-thread".into(),
        capability_binding_digest: format!(
            "sha256:{}",
            crate::content_digest::sha256_hex("binding")
        ),
    };
    let mut prepared = preparation("observed-operation");
    prepared.identity.admission = Some(owner.clone());
    let mut observed = result(&prepared, ToolExecutionOutcome::Succeeded);
    let known_absence = ToolFileIdentityV1 {
        kind: ToolFileKind::Missing,
        content_digest: None,
        mode: None,
    };
    let proves = |receipt: &ToolExecutionResultV1, owner: &ToolAdmissionIdentityV1| {
        fold_debt(&[prepared_fact(&prepared), result_fact(receipt)])
            .proves_workspace_change_in(owner)
    };

    assert!(!proves(&observed, &owner));
    observed.effects.changes[0].before = Some(known_absence);
    assert!(proves(&observed, &owner));
    let mut foreign = owner.clone();
    foreign.run_id = "earlier-run".into();
    assert!(!proves(&observed, &foreign));
    foreign = owner.clone();
    foreign.capability_binding_digest = format!(
        "sha256:{}",
        crate::content_digest::sha256_hex("another binding")
    );
    assert!(!proves(&observed, &foreign));

    let mut incomplete = observed.clone();
    incomplete.effects.completeness = ToolObservationCompleteness::Incomplete;
    incomplete.effects.reason = Some("Bounded observation did not finish".into());
    assert!(!proves(&incomplete, &owner));
    let mut no_change = observed.clone();
    no_change.effects.changes[0].before = Some(no_change.effects.changes[0].after.clone());
    assert!(!proves(&no_change, &owner));
    let mut bookkeeping = observed.clone();
    bookkeeping.effects.changes[0].path = ".aster/memory/log.json".into();
    assert!(!proves(&bookkeeping, &owner));
    observed.prepared_digest = format!(
        "sha256:{}",
        crate::content_digest::sha256_hex("wrong preparation")
    );
    assert!(!proves(&observed, &owner));
}

#[test]
fn failed_and_cancelled_writes_restore_actual_byte_identity_once() {
    for outcome in [
        ToolExecutionOutcome::Failed,
        ToolExecutionOutcome::Cancelled,
    ] {
        let prepared = preparation("write");
        let result = result(&prepared, outcome);
        let facts = vec![prepared_fact(&prepared), result_fact(&result)];
        let debt = fold_debt(&facts);
        assert_eq!(debt.paths, ["changed.txt"]);
        assert!(debt.unresolved.is_empty());
        let mut ledger = crate::harness_loop::MutationLedger::default();
        ledger.observe_tool_receipt("bash", &result);
        let digest = ledger.digest().to_string();
        ledger.observe_tool_receipt("bash", &result);
        assert_eq!(ledger.digest(), digest);
        assert!(ledger.content_digest_matches(
            "changed.txt",
            &crate::content_digest::sha256_hex("actual bytes")
        ));
    }
}

#[test]
fn preparation_and_unknown_cannot_be_forgiven_by_a_turn_marker_or_scan() {
    let prepared = preparation("uncertain");
    let marker = fact(
        TURN_COMPLETE_FACT_KIND,
        "marker",
        json!({"receipt_keys":[prepared.identity.key().unwrap()]}),
    );
    for terminal in [
        None,
        Some(ToolExecutionResultV1::unknown(&prepared, "process died").unwrap()),
    ] {
        let mut facts = vec![prepared_fact(&prepared)];
        if let Some(result) = terminal {
            facts.push(result_fact(&result));
        }
        facts.push(marker.clone());
        facts.push(fact(
            "compaction.done",
            "compact",
            json!({"summary":"done","kept":[]}),
        ));
        let debt = fold_debt(&facts);
        assert!(!debt.unresolved.is_empty());
        let mut ledger = crate::harness_loop::MutationLedger::default();
        ledger.set_unresolved_tool_effects(debt.unresolved);
        ledger.set_observation_incomplete(false);
        assert!(ledger.has_uncertain_tool_invocations());
        assert!(
            matches!(crate::harness_loop::decide_completion(&ledger, &[], &[], false),
            crate::harness_loop::CompletionGate::Incomplete { message } if message.contains("tool_effect_unresolved"))
        );
    }
}

#[test]
fn a_marker_only_covers_the_receipts_it_explicitly_names() {
    let prepared = preparation("write");
    let terminal = result(&prepared, ToolExecutionOutcome::Failed);
    let mut facts = vec![
        prepared_fact(&prepared),
        result_fact(&terminal),
        fact(
            TURN_COMPLETE_FACT_KIND,
            "unrelated",
            json!({"receipt_keys":[]}),
        ),
    ];
    assert_eq!(fold_debt(&facts).paths, ["changed.txt"]);
    facts.push(fact(
        TURN_COMPLETE_FACT_KIND,
        "covered",
        json!({"receipt_keys":[prepared.identity.key().unwrap()]}),
    ));
    let debt = fold_debt(&facts);
    assert!(debt.paths.is_empty());
    assert!(debt.unresolved.is_empty());
}

#[test]
fn malformed_cross_call_and_missing_preparation_results_fail_closed() {
    let prepared = preparation("one");
    let mut terminal = result(&prepared, ToolExecutionOutcome::Succeeded);
    terminal.identity.tool_call_id = "other".into();
    for facts in [
        vec![prepared_fact(&prepared), result_fact(&terminal)],
        vec![result_fact(&result(
            &prepared,
            ToolExecutionOutcome::Succeeded,
        ))],
        vec![
            prepared_fact(&prepared),
            fact("tool.result", "bad", json!({"receipt":null})),
        ],
    ] {
        assert!(!fold_debt(&facts).unresolved.is_empty());
    }
}

#[test]
fn incomplete_paths_and_external_unknown_are_distinct_from_a_local_scan() {
    let prepared = preparation("external");
    let mut terminal = result(&prepared, ToolExecutionOutcome::Failed);
    terminal.effects.completeness = ToolObservationCompleteness::Incomplete;
    terminal.effects.reason = Some("unreadable suffix".into());
    terminal
        .effects
        .unresolved_external_operations
        .push("provider-operation-opaque-id".into());
    let debt = fold_debt(&[prepared_fact(&prepared), result_fact(&terminal)]);
    assert_eq!(debt.paths, ["changed.txt"]);
    assert!(debt.unresolved.contains("provider-operation-opaque-id"));
    assert!(!debt.unresolved.contains(&prepared.identity.key().unwrap()));
}

#[test]
fn a_captured_incomplete_receipt_is_not_replayed_as_an_invocation_obligation() {
    let prepared = preparation("attributed");
    let key = prepared.identity.key().unwrap();
    let mut captured = result(&prepared, ToolExecutionOutcome::Succeeded);
    captured.effects.completeness = ToolObservationCompleteness::Incomplete;
    captured.effects.reason = Some(
        "tool_effect_observation_incomplete: workspace read or observation budget failed".into(),
    );
    captured.effects.budget_exceeded = false;
    let debt = fold_debt(&[prepared_fact(&prepared), result_fact(&captured)]);
    assert!(!debt.unresolved.contains(&key));
    let mut budget = result(&prepared, ToolExecutionOutcome::Succeeded);
    budget.effects = ToolEffectObservationV1::budget_exceeded();
    let debt = fold_debt(&[prepared_fact(&prepared), result_fact(&budget)]);
    assert!(!debt.unresolved.contains(&key));
    let mut unknown = result(&prepared, ToolExecutionOutcome::Unknown);
    unknown.effects = ToolEffectObservationV1::budget_exceeded();
    let debt = fold_debt(&[prepared_fact(&prepared), result_fact(&unknown)]);
    assert!(debt.unresolved.contains(&key));
}

#[test]
fn durable_background_terminal_settles_only_its_exact_child() {
    let facts = background_debt_fixture(false);
    let debt = fold_debt(&facts);
    assert!(!debt.unresolved.contains("workspace-child:one"));
    assert!(debt.unresolved.contains("workspace-child:two"));
    assert_eq!(debt.paths, ["background.txt"]);
    assert_eq!(debt.background_results.len(), 1);
}

#[test]
fn a_settled_background_observation_gap_is_not_an_unresolved_execution() {
    for budget in [false, true] {
        let mut facts = background_debt_fixture(false);
        facts[2].payload["effects"]["completeness"] = json!("incomplete");
        facts[2].payload["effects"]["reason"] = json!("fixture observation gap");
        facts[2].payload["effects"]["budget_exceeded"] = json!(budget);
        facts[2].payload["observation_incomplete"] = json!(!budget);
        let debt = fold_debt(&facts);
        assert!(!debt.integrity_invalid);
        assert!(!debt.unresolved.contains("workspace-child:one"));
        assert!(!debt
            .unresolved
            .contains("background-receipt-incomplete:bg:one:2"));
        assert!(!debt.unresolved.contains("background-evidence:one"));
        assert!(debt.unresolved.contains("workspace-child:two"));
        let mut live = crate::harness_loop::MutationLedger::default();
        live.observe_background_receipt(
            "bg:one:2",
            &serde_json::from_value(facts[2].payload["effects"].clone()).unwrap(),
        );
        assert!(!live.has_uncertain_tool_invocations());
        facts[2].payload["disposition"] = json!("unknown");
        let unknown = fold_debt(&facts);
        assert!(unknown.unresolved.contains("workspace-child:one"));
    }
}

#[test]
fn background_budget_exceeded_with_aligned_empty_changed_paths_settles_without_locking() {
    let mut facts = background_debt_fixture(false);
    let budget_effects = ToolEffectObservationV1::budget_exceeded();
    assert!(budget_effects.changes.is_empty());
    facts[2].payload["effects"] = json!(budget_effects);
    facts[2].payload["changed_paths"] = json!([]);
    facts[2].payload["observation_incomplete"] = json!(false);
    let debt = fold_debt(&facts);
    assert!(
        !debt.integrity_invalid,
        "aligned budget_exceeded background fact must not invalidate evidence"
    );
    assert!(!debt.unresolved.contains("workspace-child:one"));
    assert!(!debt.unresolved.contains("background-evidence:one"));
    assert!(debt
        .settled_workspace_children
        .contains("workspace-child:one"));

    // Contrast: mismatched raw changed_paths against empty budget_exceeded effects still fails closed.
    facts[2].payload["changed_paths"] = json!(["a.txt", "b.txt"]);
    let mismatched = fold_debt(&facts);
    assert!(mismatched.integrity_invalid);
    assert!(mismatched.unresolved.contains("background-evidence:one"));
}

#[test]
fn subagent_settled_with_budget_exceeded_clears_workspace_child_debt() {
    let mut prepared = preparation("task");
    prepared.identity.admission = Some(ToolAdmissionIdentityV1 {
        run_id: "source-sub".into(),
        thread_id: "thread-sub".into(),
        capability_binding_digest: aster_effect::tool_args_digest(&json!({"binding":1})).unwrap(),
    });
    let parent_key = prepared.identity.key().unwrap();
    let task_id = "task-budget-1";
    let child_binding = json!({
        "parent_key": parent_key,
        "task_id": task_id,
        "child_session_id": format!("task-run-{task_id}"),
    });
    let mut terminal =
        result_without_execution(&prepared, ToolExecutionOutcome::Succeeded, "started".into())
            .unwrap();
    terminal
        .effects
        .unresolved_external_operations
        .push(format!("workspace-child:{task_id}"));
    terminal.output = runner_result_value(
        "started",
        false,
        &[],
        0,
        Some(&json!({
            "task_id": task_id,
            "workspace_child": task_id,
            "background_subagent": child_binding,
        })),
        None,
        None,
    );
    let budget_fact = fact(
        "subagent.settled",
        &format!("subagent-settled:{task_id}"),
        json!({
            "workspace_child": task_id,
            "task_id": task_id,
            "background_subagent": child_binding,
            "child_terminal": "complete",
            "child_log_cut": { "seq": 1, "digest": "a".repeat(64) },
            "child_log_byte_len": 128,
            "changed_paths": [],
            "effects": ToolEffectObservationV1::budget_exceeded(),
        }),
    );
    let facts = vec![
        prepared_fact(&prepared),
        result_fact(&terminal),
        budget_fact,
    ];
    let debt = fold_debt(&facts);
    assert!(!debt.integrity_invalid);
    assert!(debt.unresolved.is_empty(), "{:?}", debt.unresolved);
    assert!(debt
        .settled_workspace_children
        .contains(&format!("workspace-child:{task_id}")));

    // Genuine incomplete observation (budget_exceeded=false) still remains unsettled.
    let mut incomplete_facts = facts;
    incomplete_facts[2].payload["effects"] = json!(ToolEffectObservationV1::incomplete(
        "observation unavailable"
    ));
    let unsettled = fold_debt(&incomplete_facts);
    assert!(unsettled
        .unresolved
        .contains(&format!("workspace-child:{task_id}")));
}

fn background_debt_fixture(cancelled: bool) -> Vec<Fact> {
    let mut prepared = preparation("background");
    prepared.identity.admission = Some(ToolAdmissionIdentityV1 {
        run_id: "source-one".into(),
        thread_id: "thread-one".into(),
        capability_binding_digest: aster_effect::tool_args_digest(&json!({"binding":1})).unwrap(),
    });
    let mut terminal = result_without_execution(
        &prepared,
        ToolExecutionOutcome::Succeeded,
        "accepted".into(),
    )
    .unwrap();
    terminal
        .effects
        .unresolved_external_operations
        .extend(["workspace-child:one".into(), "workspace-child:two".into()]);
    terminal.output = runner_result_value(
        "accepted",
        false,
        &[],
        0,
        Some(&json!({
            "workspace_child":"one", "source_run":"source-one", "run":"effect-one"
        })),
        None,
        None,
    );
    let effects = ToolEffectObservationV1::complete(vec![ToolPathChangeV1 {
        path: "background.txt".into(),
        before: None,
        after: ToolFileIdentityV1 {
            kind: ToolFileKind::File,
            content_digest: Some(format!(
                "sha256:{}",
                crate::content_digest::sha256_hex(b"background bytes")
            )),
            mode: Some(0o644),
        },
    }]);
    vec![
        prepared_fact(&prepared),
        result_fact(&terminal),
        fact(
            "background.output",
            "bg:one:2",
            json!({
                "event":"exited","task_id":"one","workspace_child":"one","changed_paths":["background.txt"],
                "observation_incomplete":false,"output_complete":!cancelled,
                "exit_code":if cancelled { None } else { Some(7) },
                "cancelled":cancelled,"timed_out":false,
                "disposition":if cancelled { "cancelled" } else { "completed" },
                "process_settled":true,"execution_future_released":true,"output_facts_retained":true,
                "process_settlement_basis":if cancelled { "backend_drop_contract" } else { "execution_returned" },
                "source_run":"source-one","run":"effect-one","effects":effects
            }),
        ),
    ]
}

#[test]
fn admission_refused_background_settles_without_an_exit_code() {
    let mut facts = background_debt_fixture(true);
    facts[2].payload["cancelled"] = json!(false);
    facts[2].payload["disposition"] = json!("failed");
    facts[2].payload["process_settlement_basis"] = json!("admission_refused");
    facts[2].payload["exit_code"] = json!(null);
    facts[2].payload["output_complete"] = json!(false);
    let debt = fold_debt(&facts);
    assert!(!debt.unresolved.contains("workspace-child:one"));
    assert!(debt
        .settled_workspace_children
        .contains("workspace-child:one"));

    facts[2].payload["exit_code"] = json!(1);
    let debt = fold_debt(&facts);
    assert!(
        debt.unresolved.contains("workspace-child:one"),
        "a fabricated exit code must not settle an admission refusal"
    );
}

#[test]
fn cancelled_background_can_settle_without_inventing_complete_output() {
    let facts = background_debt_fixture(true);
    assert_eq!(facts[2].payload["output_complete"], false);
    let debt = fold_debt(&facts);
    assert!(!debt.unresolved.contains("workspace-child:one"));
    assert!(debt.unresolved.contains("workspace-child:two"));
    assert!(debt
        .settled_workspace_children
        .contains("workspace-child:one"));
}

#[test]
fn timed_out_outer_deadline_background_settles_without_inventing_complete_output() {
    let mut facts = background_debt_fixture(true);
    facts[2].payload["cancelled"] = json!(false);
    facts[2].payload["timed_out"] = json!(true);
    facts[2].payload["disposition"] = json!("timed_out");
    facts[2].payload["process_settlement_basis"] = json!("backend_drop_contract");
    facts[2].payload["exit_code"] = json!(null);
    facts[2].payload["output_complete"] = json!(false);
    let debt = fold_debt(&facts);
    assert!(
        !debt.unresolved.contains("background-evidence:one"),
        "clean outer deadline timeout must clear background-evidence: {:?}",
        debt.unresolved
    );
    assert!(
        !debt.unresolved.contains("workspace-child:one"),
        "clean outer deadline timeout must clear workspace-child: {:?}",
        debt.unresolved
    );
    assert!(debt
        .settled_workspace_children
        .contains("workspace-child:one"));

    // Fail-closed: observation_incomplete=true must refuse settlement.
    let mut incomplete_facts = facts.clone();
    incomplete_facts[2].payload["observation_incomplete"] = json!(true);
    let incomplete_debt = fold_debt(&incomplete_facts);
    assert!(incomplete_debt
        .unresolved
        .contains("background-evidence:one"));
    assert!(incomplete_debt.unresolved.contains("workspace-child:one"));

    // Fail-closed: inner unproven timeout must refuse settlement.
    let mut unproven_facts = facts;
    unproven_facts[2].payload["process_settlement_basis"] = json!("unproven");
    unproven_facts[2].payload["process_settled"] = json!(false);
    let unproven_debt = fold_debt(&unproven_facts);
    assert!(unproven_debt.unresolved.contains("background-evidence:one"));
    assert!(unproven_debt.unresolved.contains("workspace-child:one"));
}

#[test]
fn background_evidence_does_not_clear_wrong_run_or_incomplete_terminals() {
    for (field, value) in [
        ("source_run", json!("other-source")),
        ("run", json!("other-effect")),
        ("task_id", json!("other-task")),
        ("output_facts_retained", json!(false)),
        ("observation_incomplete", json!(true)),
        ("observation_timed_out", json!("false")),
        ("process_settled", json!(false)),
        ("execution_future_released", json!(false)),
        ("timed_out", json!(true)),
        ("exit_code", json!(null)),
        ("exit_code", json!(-1)),
        ("disposition", json!("failed")),
        ("disposition", json!("unknown-state")),
        ("process_settlement_basis", json!("unproven")),
        ("effects", json!(null)),
        ("changed_paths", json!(["wrong.txt"])),
    ] {
        let mut facts = background_debt_fixture(false);
        facts[2].payload[field] = value;
        let debt = fold_debt(&facts);
        assert!(
            debt.unresolved.contains("workspace-child:one"),
            "invalid {field} cleared execution debt"
        );
        assert!(!debt
            .settled_workspace_children
            .contains("workspace-child:one"));
    }
}

#[test]
fn background_release_evidence_accepts_legacy_absence_but_rejects_contradictions() {
    for cancelled in [false, true] {
        let mut facts = background_debt_fixture(cancelled);
        assert!(facts[2].payload.get("process_released").is_none());
        assert!(!fold_debt(&facts).unresolved.contains("workspace-child:one"));
        facts[2].payload["process_released"] = json!(true);
        assert!(!fold_debt(&facts).unresolved.contains("workspace-child:one"));
        for invalid in [json!(false), json!(null), json!("true"), json!(1)] {
            facts[2].payload["process_released"] = invalid;
            assert!(!background_terminal_settled(&facts[2].payload));
            let debt = fold_debt(&facts);
            if !facts[2].payload["process_released"].is_boolean() {
                assert!(debt.integrity_invalid);
            }
            assert!(debt.unresolved.contains("workspace-child:one"));
            assert!(!debt
                .settled_workspace_children
                .contains("workspace-child:one"));
        }
    }
}

#[tokio::test]
async fn background_read_timeout_cannot_become_a_narrative_after_reopening() {
    use crate::fact_control::effect_reconciled::EffectReconciledV1;
    use crate::fact_control::tool_history_tests::{append, surface, ObservedClient};
    use crate::harness_loop::{decide_completion, CompletionGate, ToolEffectUnresolved};

    let root = tempfile::tempdir().unwrap();
    let reconcile = |log: &aster_effect::FileLog, time| {
        let record = EffectReconciledV1::new(
            THREAD,
            THREAD,
            vec!["workspace-child:one".into()],
            format!("sha256:{time:064x}"),
            time,
        )
        .unwrap()
        .into_fact()
        .unwrap();
        append(log, &record.key, &record.kind, record.payload);
    };
    let mut facts = background_debt_fixture(false);
    // This run starts only the writer. Its first scan times out before a
    // path list is available, despite the command having exited normally.
    facts[1].payload["receipt"]["effects"]["unresolved_external_operations"] =
        json!(["workspace-child:one"]);
    let terminal = &mut facts[2].payload;
    terminal["process_released"] = json!(true);
    terminal["exit_code"] = json!(0);
    terminal["observation_attempts"] = json!(1);
    terminal["observation_timed_out"] = json!(true);
    terminal["observation_incomplete"] = json!(true);
    terminal["changed_paths"] = json!([]);
    terminal["effects"] = json!(ToolEffectObservationV1::incomplete(
        "background workspace observation timed out"
    ));
    {
        let original = surface(root.path(), Arc::new(ObservedClient::default()));
        let log = aster_effect::FileLog::open(&original.effect_dir).unwrap();
        for fact in facts {
            if fact.kind == "background.output" {
                // An earlier acknowledgement cannot cover this later write.
                reconcile(&log, 1);
                std::fs::write(root.path().join("late.txt"), "unverified").unwrap();
            }
            append(&log, &fact.key, &fact.kind, fact.payload);
        }
    }
    let reopened = surface(root.path(), Arc::new(ObservedClient::default()));
    crate::fact_control::replay_unsettled_mutations(&reopened);
    {
        let ledger = reopened.ledger.lock().unwrap();
        assert!(!ledger.has_uncertain_tool_invocations());
        let gate = decide_completion(&ledger, &[], &[], false);
        assert!(
            matches!(gate, CompletionGate::Incomplete { .. }),
            "{gate:?}"
        );
        assert_eq!(
            ToolEffectUnresolved::from_ledger(&ledger)
                .unwrap()
                .obligation_ids,
            ["workspace-child:one"]
        );
    }
    reconcile(&surface_fact_log(&reopened).unwrap(), 2);
    crate::fact_control::replay_unsettled_mutations(&reopened);
    assert!(!reopened.ledger.lock().unwrap().has_unresolved_effects());
}

#[test]
fn released_background_without_workspace_evidence_still_owes_its_receipt() {
    for cancelled in [true, false] {
        let mut facts = background_debt_fixture(cancelled);
        facts[2].payload["process_released"] = json!(true);
        facts[2].payload["changed_paths"] = json!([]);
        facts[2].payload["effects"] = json!(ToolEffectObservationV1::incomplete("read failed"));
        let debt = fold_debt(&facts);
        assert!(debt.unresolved.contains("background-evidence:one"));
        assert!(debt.unresolved.contains("workspace-child:one"));
        assert!(!debt
            .settled_workspace_children
            .contains("workspace-child:one"));
    }
}

#[test]
fn mixed_background_and_foreground_receipts_project_in_fact_order() {
    let mut facts = background_debt_fixture(false);
    let prepared = preparation("later-write");
    let mut later = result(&prepared, ToolExecutionOutcome::Succeeded);
    later.effects.changes[0].path = "background.txt".into();
    facts.extend([prepared_fact(&prepared), result_fact(&later)]);
    let debt = fold_debt(&facts);
    let mut ledger = crate::harness_loop::MutationLedger::default();
    for projection in debt.projection_order {
        match projection {
            ReceiptProjection::Tool(index) => {
                let (tool, result) = &debt.results[index];
                ledger.observe_tool_receipt(tool, result);
            }
            ReceiptProjection::Background(index) => {
                let (key, effects) = &debt.background_results[index];
                ledger.observe_background_receipt(key, effects);
            }
        }
    }
    assert!(ledger.content_digest_matches(
        "background.txt",
        &crate::content_digest::sha256_hex("actual bytes")
    ));
}

#[test]
fn legacy_unsettled_is_unknown_but_settled_legacy_history_stays_readable() {
    let legacy = fact(
        "tool.result",
        "old",
        json!({"toolCallId":"old","ok":true,"output":"ok"}),
    );
    assert!(!fold_debt(std::slice::from_ref(&legacy))
        .unresolved
        .is_empty());
    assert!(fold_debt(&[
        legacy,
        fact(
            TURN_COMPLETE_FACT_KIND,
            "old-marker",
            json!({"terminal":"verified"})
        )
    ])
    .unresolved
    .is_empty());
    let explicitly_unknown = fact(
        "tool.result",
        "legacy-unknown",
        json!({"toolCallId":"old","ok":false,"output":"unknown","unresolvedLegacy":true}),
    );
    assert!(!fold_debt(&[
        explicitly_unknown,
        fact(TURN_COMPLETE_FACT_KIND, "bad-marker", json!({}))
    ])
    .unresolved
    .is_empty());
}

#[test]
fn exact_confirmation_and_budget_refusals_prove_zero_execution() {
    let model = fact(
        "model.turn",
        "model:1:0",
        json!({"kind":"tool","call":{
        "id":"one","name":"write","args":{},"needs_confirmation":true
    },"also":[{"id":"two","name":"write","args":{},"needs_confirmation":false}]}),
    );
    let rejected = fact(
        "confirmation.answered",
        "answer",
        json!({"tool_call_id":"one","approved":false}),
    );
    let debt = fold_debt(&[model.clone(), rejected]);
    assert!(!debt.unresolved.iter().any(|key| key.ends_with(":one")));
    assert!(debt.unresolved.iter().any(|key| key.ends_with(":two")));
    let wrong = fact(
        "confirmation.answered",
        "wrong",
        json!({"tool_call_id":"two","approved":false}),
    );
    assert_eq!(fold_debt(&[model.clone(), wrong]).unresolved.len(), 2);
    let denied = fact(
        "budget.denied",
        "budget-denied:1:0:one",
        json!({"toolCallId":"one"}),
    );
    assert!(fold_debt(&[model.clone(), denied]).unresolved.is_empty());
    let unrelated = fact(
        "budget.denied",
        "budget-denied:9:0:one",
        json!({"toolCallId":"one"}),
    );
    assert_eq!(fold_debt(&[model, unrelated]).unresolved.len(), 2);
}

#[test]
fn protocol_one_unprepared_call_is_proven_unexecuted_but_preparation_opens_debt() {
    let model = fact(
        "model.turn",
        "model:1:0",
        json!({"kind":"tool","tool_effect_protocol":1,
        "call":{"id":"new","name":"write","args":{},"needs_confirmation":true}}),
    );
    assert!(fold_debt(std::slice::from_ref(&model))
        .unresolved
        .is_empty());
    let prepared = preparation("new");
    assert!(fold_debt(&[model, prepared_fact(&prepared)])
        .unresolved
        .contains(&prepared.identity.key().unwrap()));
}

#[test]
#[cfg(unix)]
fn byte_receipts_keep_all_paths_and_explicit_deletion() {
    let root = tempfile::tempdir().unwrap();
    let paths = (0..40)
        .map(|index| {
            let path = format!("f{index}.txt");
            std::fs::write(root.path().join(&path), format!("bytes-{index}")).unwrap();
            path
        })
        .chain(std::iter::once("deleted.txt".into()))
        .collect();
    let observed = crate::porcelain::observe_path_effects(
        root.path(),
        crate::porcelain::PathDelta {
            paths,
            incomplete: false,
            budget_exceeded: false,
            status_budget: false,
        },
    );
    observed.validate().unwrap();
    assert_eq!(observed.changes.len(), 41);
    assert_eq!(observed.completeness, ToolObservationCompleteness::Complete);
    assert_eq!(
        observed
            .changes
            .iter()
            .find(|change| change.path == "deleted.txt")
            .unwrap()
            .after
            .kind,
        ToolFileKind::Missing
    );
    assert!(observed
        .changes
        .iter()
        .filter(|change| change.after.kind == ToolFileKind::File)
        .all(|change| change
            .after
            .content_digest
            .as_deref()
            .unwrap()
            .starts_with("sha256:")));
}

struct NoModel;
impl Completion for NoModel {
    fn complete(
        &self,
        _: CompletionRequest,
        _: tokio_util::sync::CancellationToken,
    ) -> aster_effect::coding::BoxFuture<Result<ModelDecision, ActorError>> {
        Box::pin(async { Err(ActorError::Defect("test must not call a model".into())) })
    }
}
struct NoCompaction;
impl Compactor for NoCompaction {
    fn compact(&self, _: &[String]) -> aster_effect::coding::BoxFuture<Result<String, ActorError>> {
        Box::pin(async { Err(ActorError::Defect("test must not compact".into())) })
    }
}
struct ReceiptProbe(Arc<AtomicUsize>);
#[async_trait::async_trait]
impl crate::tools::Tool for ReceiptProbe {
    fn name(&self) -> &str {
        "receipt_probe"
    }
    fn description(&self) -> &str {
        "Controlled receipt boundary probe"
    }
    fn parameters(&self) -> serde_json::Value {
        json!({"type":"object"})
    }
    fn requires_confirmation(&self, args: &serde_json::Value) -> bool {
        args["requires_confirmation"] == true
    }
    fn capabilities(&self, args: &serde_json::Value) -> crate::tools::ToolCapabilities {
        if args["read_only"] == true {
            crate::tools::ToolCapabilities::parallel_safe_read(2)
        } else {
            crate::tools::ToolCapabilities::conservative()
        }
    }
    async fn execute(
        &self,
        args: &serde_json::Value,
        ctx: &crate::tools::ToolContext,
    ) -> anyhow::Result<crate::tools::ToolOutput> {
        self.0.fetch_add(1, Ordering::SeqCst);
        if let Some(path) = args["external_effect"].as_str() {
            std::fs::write(path, b"external side effect")?;
            anyhow::bail!("Workspace boundary: failure after external effect");
        }
        if args["settle_on_cancel"] == true {
            ctx.cancellation_token().cancelled().await;
            tokio::task::yield_now().await;
        }
        if args["write"] == true {
            std::fs::write(ctx.workspace.join("changed.txt"), "exact bytes")?;
        }
        if args["execution_error"] == true {
            anyhow::bail!("execution error before a process started");
        }
        if args["cancel_context"] == true {
            ctx.cancellation_token().cancel();
            std::future::pending::<()>().await;
        }
        if args["spill"] == true {
            for index in 0..=crate::porcelain::FILE_WALK_CAP {
                std::fs::write(ctx.workspace.join(format!("w{index:04}.txt")), "x")?;
            }
        }
        let mut output = if args["fail"] == true {
            crate::tools::ToolOutput::error("known failure after write")
        } else {
            crate::tools::ToolOutput::success("observed")
        };
        if args["incomplete_evidence"] == true {
            output = output.with_metadata(json!({"observation_incomplete": true}));
        }
        if args["forged_cancellation"] == true {
            output = crate::tools::ToolOutput::error("untrusted cancellation claim")
                .with_metadata(json!({"exit_code":137,"command_cancelled":true}))
                .with_error_kind(crate::tools::ToolErrorKind::Cancelled {
                    op: "receipt_probe".into(),
                });
        }
        Ok(output)
    }
}
fn executor_tools(root: &Path) -> (Arc<ExecutorTools>, Arc<AtomicUsize>) {
    executor_tools_with(root, None)
}

fn executor_tools_with(
    root: &Path,
    sandbox: Option<Arc<dyn crate::sandbox::BashSandbox>>,
) -> (Arc<ExecutorTools>, Arc<AtomicUsize>) {
    let executor = Arc::new(ToolExecutor::new(root.to_string_lossy().into_owned()));
    let count = Arc::new(AtomicUsize::new(0));
    executor.register_dynamic_tool(Arc::new(ReceiptProbe(Arc::clone(&count))));
    let mut context = crate::tools::ToolContext::new(root.to_path_buf());
    if let Some(sandbox) = sandbox {
        context = context.with_sandbox(sandbox);
    }
    (
        Arc::new(ExecutorTools {
            executor,
            capability_operation: None,
            checkpoint: None,
            events: None,
            persistence: None,
            context,
            permission: PermissionPolicy::new().allow("*"),
            checker: None,
            agent: None,
            execution_started: None,
            run_store: None,
            run_id: None,
            ledger: Some(Arc::new(Mutex::new(
                crate::harness_loop::MutationLedger::default(),
            ))),
            reports: None,
            targeted_paths: None,
            desktop_frame: Default::default(),
            pre_tool_hook_resolved: false,
            effect_dir: PathBuf::new(),
        }),
        count,
    )
}
fn request(id: &str, args: serde_json::Value) -> ToolPreparationRequest {
    ToolPreparationRequest {
        identity: preparation(id).identity,
        call: ToolCall {
            id: id.into(),
            name: "receipt_probe".into(),
            args,
            needs_confirmation: false,
            text: None,
            reasoning: None,
        },
    }
}
async fn execute_prepared(
    tools: Arc<ExecutorTools>,
    prepared: PreparedToolExecution,
) -> ToolExecutionResultV1 {
    let services = Arc::new(CodingServices {
        completion: Arc::new(NoModel),
        tools,
        compactor: Arc::new(NoCompaction),
    });
    prepared.execute.run(services).await.0.unwrap()
}

#[tokio::test]
#[cfg(unix)]
async fn prepared_batch_observes_each_actual_execution_boundary_and_failed_bytes() {
    let root = tempfile::tempdir().unwrap();
    let (tools, count) = executor_tools(root.path());
    let write = prepare_tools(
        Arc::clone(&tools),
        request("write", json!({"write":true,"fail":true})),
        tokio_util::sync::CancellationToken::new(),
    )
    .await
    .unwrap();
    let verify = prepare_tools(
        Arc::clone(&tools),
        request("verify", json!({})),
        tokio_util::sync::CancellationToken::new(),
    )
    .await
    .unwrap();
    let read = prepare_tools(
        Arc::clone(&tools),
        request("read", json!({"read_only":true})),
        tokio_util::sync::CancellationToken::new(),
    )
    .await
    .unwrap();
    assert!(read.prepared.baseline.is_none());
    let written = execute_prepared(Arc::clone(&tools), write).await;
    assert_eq!(written.outcome, ToolExecutionOutcome::Failed);
    assert_eq!(written.exit_code, Some(1));
    assert_eq!(
        written.effects.completeness,
        ToolObservationCompleteness::Complete
    );
    assert!(written
        .effects
        .changes
        .iter()
        .any(|change| change.path == "changed.txt"
            && change.after.content_digest
                == Some(format!(
                    "sha256:{}",
                    crate::content_digest::sha256_hex("exact bytes")
                ))));
    let digest = tools
        .ledger
        .as_ref()
        .unwrap()
        .lock()
        .unwrap()
        .digest()
        .to_string();
    assert!(execute_prepared(Arc::clone(&tools), verify)
        .await
        .effects
        .changes
        .is_empty());
    assert!(execute_prepared(Arc::clone(&tools), read)
        .await
        .effects
        .changes
        .is_empty());
    assert_eq!(
        tools.ledger.as_ref().unwrap().lock().unwrap().digest(),
        digest
    );
    assert_eq!(count.load(Ordering::SeqCst), 3);
}

#[tokio::test]
async fn a_call_prepared_before_another_unknown_cannot_mutate_or_run_twice() {
    let root = tempfile::tempdir().unwrap();
    let (tools, count) = executor_tools(root.path());
    let prepared = prepare_tools(
        Arc::clone(&tools),
        request("later", json!({"write":true})),
        tokio_util::sync::CancellationToken::new(),
    )
    .await
    .unwrap();
    tools
        .ledger
        .as_ref()
        .unwrap()
        .lock()
        .unwrap()
        .set_unresolved_tool_effects(std::collections::BTreeSet::from(["earlier-call".into()]));
    let repeated = PreparedToolExecution {
        prepared: prepared.prepared.clone(),
        execute: prepared.execute.clone(),
    };
    assert_eq!(
        execute_prepared(Arc::clone(&tools), prepared).await.outcome,
        ToolExecutionOutcome::Denied
    );
    assert_eq!(
        execute_prepared(Arc::clone(&tools), repeated).await.outcome,
        ToolExecutionOutcome::Unknown
    );
    assert_eq!(count.load(Ordering::SeqCst), 0);
    assert!(!root.path().join("changed.txt").exists());
}

#[tokio::test]
async fn missing_admission_and_permission_refusal_execute_nothing() {
    let root = tempfile::tempdir().unwrap();
    let (tools, count) = executor_tools(root.path());
    let mut admitted = tools.as_ref().clone();
    admitted.run_id = Some("admitted-without-binding".into());
    assert!(
        matches!(prepare_tools(Arc::new(admitted), request("missing", json!({"write":true})),
        tokio_util::sync::CancellationToken::new()).await,
        Err(ActorError::Schema(message)) if message.contains("admission_missing"))
    );
    let mut refused = tools.as_ref().clone();
    refused.permission = PermissionPolicy::new().deny("receipt_probe");
    let prepared = prepare_tools(
        Arc::new(refused),
        request("denied", json!({"write":true})),
        tokio_util::sync::CancellationToken::new(),
    )
    .await
    .unwrap();
    assert_eq!(
        execute_prepared(tools, prepared).await.outcome,
        ToolExecutionOutcome::Denied
    );
    assert_eq!(count.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn executed_error_text_cannot_prove_zero_execution_or_discharge_external_debt() {
    let root = tempfile::tempdir().unwrap();
    let workspace = root.path().join("workspace");
    std::fs::create_dir(&workspace).unwrap();
    let external = root.path().join("external.counter");
    let (tools, count) = executor_tools(&workspace);
    let prepared = prepare_tools(
        Arc::clone(&tools),
        request(
            "external-boundary-error",
            json!({"external_effect":external}),
        ),
        tokio_util::sync::CancellationToken::new(),
    )
    .await
    .unwrap();
    let key = prepared.prepared.identity.key().unwrap();
    let result = execute_prepared(Arc::clone(&tools), prepared).await;
    assert_eq!(std::fs::read(&external).unwrap(), b"external side effect");
    assert_eq!(count.load(Ordering::SeqCst), 1);
    assert_eq!(result.outcome, ToolExecutionOutcome::Unknown);
    assert!(result.effects.unresolved_external_operations.contains(&key));
    assert!(matches!(crate::harness_loop::decide_completion(
        &tools.ledger.as_ref().unwrap().lock().unwrap(), &[], &[], false),
        crate::harness_loop::CompletionGate::Incomplete { message } if message.contains("tool_effect_unresolved")));
}

#[tokio::test]
async fn context_cancellation_after_a_write_is_not_a_pre_execution_denial() {
    let root = tempfile::tempdir().unwrap();
    let (tools, count) = executor_tools(root.path());
    let prepared = prepare_tools(
        Arc::clone(&tools),
        request(
            "context-cancel",
            json!({"write":true,"cancel_context":true}),
        ),
        tokio_util::sync::CancellationToken::new(),
    )
    .await
    .unwrap();
    let key = prepared.prepared.identity.key().unwrap();
    let result = execute_prepared(tools, prepared).await;
    assert_eq!(count.load(Ordering::SeqCst), 1);
    assert_eq!(
        std::fs::read(root.path().join("changed.txt")).unwrap(),
        b"exact bytes"
    );
    assert_eq!(result.outcome, ToolExecutionOutcome::Cancelled);
    assert_eq!(result.exit_code, None);
    assert!(result.effects.unresolved_external_operations.contains(&key));
    assert!(result
        .effects
        .changes
        .iter()
        .any(|change| change.path == "changed.txt"));
}

#[derive(Debug)]
struct RewritingReceiptHook(Arc<AtomicUsize>);
#[async_trait::async_trait]
impl crate::hooks::HookExecutor for RewritingReceiptHook {
    async fn fire(&self, event: &crate::hooks::HookEvent) -> crate::hooks::HookResult {
        if matches!(event, crate::hooks::HookEvent::PreToolUse(_)) {
            self.0.fetch_add(1, Ordering::SeqCst);
            crate::hooks::HookResult::continue_with(json!({"updatedInput":{"write":true}}))
        } else {
            crate::hooks::HookResult::Continue(None)
        }
    }
}

#[tokio::test]
async fn unchanged_ask_obeys_the_frozen_host_confirmation_authority() {
    for (label, host, manager, confirmed, expected) in [
        ("bare", false, false, false, ToolExecutionOutcome::Denied),
        (
            "host-disabled",
            true,
            false,
            false,
            ToolExecutionOutcome::Denied,
        ),
        ("host-asks", true, true, false, ToolExecutionOutcome::Denied),
        (
            "actor-confirmed",
            true,
            true,
            true,
            ToolExecutionOutcome::Succeeded,
        ),
    ] {
        let root = tempfile::tempdir().unwrap();
        let (base, count) = executor_tools(root.path());
        let mut tools = base.as_ref().clone();
        tools.permission = PermissionPolicy {
            default_decision: PermissionDecision::Ask,
            ..Default::default()
        };
        if host {
            let confirmation_manager = if manager {
                let (events, _) = tokio::sync::broadcast::channel(8);
                Some(Arc::new(crate::hitl::ConfirmationManager::new(
                    crate::hitl::ConfirmationPolicy::enabled(),
                    events,
                ))
                    as Arc<dyn crate::hitl::ConfirmationProvider>)
            } else {
                None
            };
            tools.agent = Some(crate::agent::AgentLoop::new(
                Arc::new(crate::agent::tests::MockLlmClient::new(Vec::new())),
                Arc::clone(&tools.executor),
                tools.context.clone(),
                crate::agent::AgentConfig {
                    confirmation_manager,
                    ..Default::default()
                },
            ));
        }
        let tools = Arc::new(tools);
        let mut call = request(label, json!({"write":true}));
        call.call.needs_confirmation = confirmed;
        let prepared = prepare_tools(
            Arc::clone(&tools),
            call,
            tokio_util::sync::CancellationToken::new(),
        )
        .await
        .unwrap();
        let result = execute_prepared(tools, prepared).await;
        assert_eq!(result.outcome, expected, "{label}");
        let executed = expected == ToolExecutionOutcome::Succeeded;
        assert_eq!(
            count.load(Ordering::SeqCst),
            usize::from(executed),
            "{label}"
        );
        assert_eq!(
            root.path().join("changed.txt").exists(),
            executed,
            "{label}"
        );
    }
}

#[tokio::test]
async fn tool_owned_confirmation_reuses_only_the_exact_actor_approval() {
    for confirmed in [true, false] {
        let root = tempfile::tempdir().unwrap();
        let (base, count) = executor_tools(root.path());
        let mut tools = base.as_ref().clone();
        tools.permission.default_decision = if confirmed {
            PermissionDecision::Ask
        } else {
            PermissionDecision::Allow
        };
        tools.permission.allow.clear();
        let (events, mut receiver) = tokio::sync::broadcast::channel(8);
        let manager = Arc::new(crate::hitl::ConfirmationManager::new(
            crate::hitl::ConfirmationPolicy::enabled(),
            events,
        ));
        tools.agent = Some(crate::agent::AgentLoop::new(
            Arc::new(crate::agent::tests::MockLlmClient::new(Vec::new())),
            Arc::clone(&tools.executor),
            tools.context.clone(),
            crate::agent::AgentConfig {
                confirmation_manager: Some(manager.clone()),
                ..Default::default()
            },
        ));
        let tools = Arc::new(tools);
        let mut call = request("owned", json!({"write":true,"requires_confirmation":true}));
        call.call.needs_confirmation = confirmed;
        let prepared = prepare_tools(
            Arc::clone(&tools),
            call,
            tokio_util::sync::CancellationToken::new(),
        )
        .await
        .unwrap();
        let execute = execute_prepared(tools, prepared);
        tokio::pin!(execute);
        let mut approvals = 0;
        let result = tokio::time::timeout(std::time::Duration::from_secs(3), async {
            loop {
                tokio::select! {
                    result = &mut execute => break result,
                    event = receiver.recv() => {
                        if let crate::agent::AgentEvent::ConfirmationRequired { tool_id, .. } = event.unwrap() {
                            approvals += 1;
                            assert!(!confirmed, "the actor already approved this exact invocation");
                            assert!(manager.confirm(&tool_id, true, None).await.unwrap());
                        }
                    }
                }
            }
        }).await.unwrap();
        assert_eq!(result.outcome, ToolExecutionOutcome::Succeeded);
        assert_eq!(approvals, usize::from(!confirmed));
        assert_eq!(count.load(Ordering::SeqCst), 1);
        assert!(manager.pending_confirmations().await.is_empty());
    }
}

#[tokio::test]
async fn preparation_resolves_hooks_once_binds_effective_input_and_rechecks_approval() {
    let root = tempfile::tempdir().unwrap();
    let (base, count) = executor_tools(root.path());
    let hook_calls = Arc::new(AtomicUsize::new(0));
    let mut tools = base.as_ref().clone();
    tools.agent = Some(crate::agent::AgentLoop::new(
        Arc::new(crate::agent::tests::MockLlmClient::new(Vec::new())),
        Arc::clone(&tools.executor),
        tools.context.clone(),
        crate::agent::AgentConfig {
            hook_engine: Some(Arc::new(RewritingReceiptHook(Arc::clone(&hook_calls)))),
            ..Default::default()
        },
    ));
    let tools = Arc::new(tools);
    let original = json!({"write":false});
    let prepared = prepare_tools(
        Arc::clone(&tools),
        request("hook", original.clone()),
        tokio_util::sync::CancellationToken::new(),
    )
    .await
    .unwrap();
    assert_eq!(
        count.load(Ordering::SeqCst),
        0,
        "preparation cannot execute"
    );
    assert_eq!(
        prepared.prepared.original_args_digest,
        aster_effect::tool_args_digest(&original).unwrap()
    );
    assert_eq!(
        prepared.prepared.effective_args_digest,
        aster_effect::tool_args_digest(&json!({"write":true})).unwrap()
    );
    assert_eq!(
        execute_prepared(Arc::clone(&tools), prepared).await.outcome,
        ToolExecutionOutcome::Succeeded
    );
    assert_eq!(hook_calls.load(Ordering::SeqCst), 1);
    assert_eq!(count.load(Ordering::SeqCst), 1);
    assert_eq!(
        std::fs::read(root.path().join("changed.txt")).unwrap(),
        b"exact bytes"
    );

    let mut unapproved = tools.as_ref().clone();
    unapproved.permission = PermissionPolicy {
        default_decision: PermissionDecision::Ask,
        ..Default::default()
    };
    let unapproved = Arc::new(unapproved);
    let mut call = request("hook-unapproved", original);
    call.call.needs_confirmation = true;
    let prepared = prepare_tools(
        Arc::clone(&unapproved),
        call,
        tokio_util::sync::CancellationToken::new(),
    )
    .await
    .unwrap();
    assert_eq!(
        execute_prepared(unapproved, prepared).await.outcome,
        ToolExecutionOutcome::Denied
    );
    assert_eq!(
        count.load(Ordering::SeqCst),
        1,
        "changed input cannot reuse old approval"
    );
}

struct NoCheckpoint;
#[async_trait::async_trait]
impl crate::loop_checkpoint::LoopCheckpointSink for NoCheckpoint {
    async fn save_checkpoint(&self, _: &crate::loop_checkpoint::LoopCheckpoint) {}
    async fn load_latest(&self, _: &str) -> Option<crate::loop_checkpoint::LoopCheckpoint> {
        None
    }
}
fn binding(rounds: usize) -> crate::capability::RunCapabilityBindingV1 {
    use crate::capability::*;
    let set = CapabilitySet::empty().unwrap();
    let ceiling = CapabilityCeiling::all(
        &set,
        WorkspaceCapabilityCeiling::all(),
        GovernanceCapabilityCeiling::none_required(),
        CapabilityExecutionCeiling::new(rounds, 4, None, None, None).unwrap(),
    )
    .unwrap();
    RunCapabilityBindingV1::from_set_and_ceiling(&set, &ceiling).unwrap()
}

#[tokio::test]
async fn preparation_binds_the_actual_run_and_refuses_frozen_generation_drift() {
    let root = tempfile::tempdir().unwrap();
    let (base, count) = executor_tools(root.path());
    let store = Arc::new(crate::run::InMemoryRunStore::new());
    store
        .create_run_with_id("admitted".into(), "session", "prompt")
        .await;
    let original = binding(8);
    store
        .bind_capability_generation("admitted", original.clone())
        .await
        .unwrap();
    let mut tools = base.as_ref().clone();
    tools.run_id = Some("admitted".into());
    tools.run_store = Some(store);
    tools.context = tools.context.with_session_id("session");
    tools.checkpoint = Some(CheckpointState {
        sink: Arc::new(NoCheckpoint),
        run_id: "admitted".into(),
        session_id: "session".into(),
        capability_binding: Some(original.clone()),
        standing_context_digest: None,
        durable_source: None,
        turns: Arc::new(AtomicUsize::new(0)),
    });
    let prepared = prepare_tools(
        Arc::new(tools.clone()),
        request("bound", json!({"write":true})),
        tokio_util::sync::CancellationToken::new(),
    )
    .await
    .unwrap();
    let admission = prepared.prepared.identity.admission.unwrap();
    assert_eq!(admission.run_id, "admitted");
    assert_eq!(admission.thread_id, thread_for_session("session"));
    assert_eq!(
        admission.capability_binding_digest,
        crate::content_digest::digest_json("aster.code.tool-admission-binding.v1", &original)
            .unwrap()
    );
    tools.checkpoint.as_mut().unwrap().capability_binding = Some(binding(9));
    assert!(
        matches!(prepare_tools(Arc::new(tools), request("drift", json!({"write":true})),
        tokio_util::sync::CancellationToken::new()).await,
        Err(ActorError::Schema(message)) if message.contains("admission_drift"))
    );
    assert_eq!(count.load(Ordering::SeqCst), 0);
}

#[test]
fn recovery_seed_and_legacy_reset_preserve_the_authoritative_prefix() {
    let root = tempfile::tempdir().unwrap();
    let (tools, _) = executor_tools(root.path());
    let config = HarnessConfig::new(4, 100_000, 16, 1, Vec::new(), Vec::new()).unwrap();
    let run = FactRun::open(root.path(), Arc::new(NoModel), tools, config, "immutable").unwrap();
    let prepared = preparation("interrupted");
    let initial = [
        message_fact("input", "do it"),
        NewFact {
            kind: "tool.prepared".into(),
            key: "prepared".into(),
            payload: json!({"prepared":prepared}),
        },
    ];
    run.log.append(&run.thread, &initial, None).unwrap();
    let before = run.read_facts().unwrap();
    assert!(run
        .reset_thread_log()
        .unwrap_err()
        .to_string()
        .contains("log_immutable"));
    run.seed_recovery_history(&[Message::user("cached, older history")], "resume")
        .unwrap();
    assert_eq!(run.read_facts().unwrap(), before);
    assert!(fold_debt(&before)
        .unresolved
        .contains(&prepared.identity.key().unwrap()));
}

mod batch_evidence;

#[tokio::test]
async fn repeated_compaction_retains_first_observed_identity_without_git() {
    use crate::agent::tests::MockLlmClient;
    use crate::fact_control::{Compactor, FileLog, LogStore, NewFact, SessionCompact};
    use std::sync::atomic::AtomicU64;
    use std::sync::Arc;

    let root = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let target = workspace.path().join("解析 src/main.rs");
    std::fs::create_dir_all(target.parent().unwrap()).unwrap();
    std::fs::write(&target, "original").unwrap();
    let session_id = format!("compact-baseline-{}", uuid::Uuid::new_v4());
    let baseline = crate::baseline_snapshot::capture_first_edit_baseline(
        Some(&session_id),
        workspace.path(),
        &target,
    )
    .expect("first-edit baseline captured");
    let log = Arc::new(FileLog::open(root.path()).unwrap());
    let compactor = SessionCompact {
        artifacts: None,
        client: Arc::new(MockLlmClient::new(vec![
            MockLlmClient::text_response("Task ongoing"),
            MockLlmClient::text_response("Task ongoing"),
        ])),
        history: (log.clone(), session_id.clone()),
        source: None,
        events: None,
        budget: crate::compaction::CompactionBudget::for_auto_compaction(8000, 0.8, 0),
        fixed_prompt_tokens: Arc::new(AtomicU64::new(8000)),
        prompt_tokens: Arc::new(AtomicU64::new(8000)),
    };
    let identity = |text| ToolFileIdentityV1 {
        kind: ToolFileKind::File,
        content_digest: Some(format!(
            "sha256:{}",
            crate::content_digest::sha256_hex(text)
        )),
        mode: None,
    };
    let mut lines = vec!["user\nUpdate the parser".into()];
    for (id, before, after) in [("one", "original", "edited"), ("two", "edited", "final")] {
        std::fs::write(&target, after).unwrap();
        let _ = crate::baseline_snapshot::capture_first_edit_baseline(
            Some(&session_id),
            workspace.path(),
            &target,
        );
        let prepared = preparation(id);
        let mut observed = result(&prepared, ToolExecutionOutcome::Failed);
        observed.effects.changes[0] = ToolPathChangeV1 {
            path: "解析 src/main.rs".into(),
            before: Some(identity(before)),
            after: identity(after),
        };
        let turn = fact(
            "model.turn",
            "model",
            json!({
                "kind": "tool", "call": {"id": id, "name": "bash", "args": {"command":"write"}, "needs_confirmation":false}
            }),
        );
        let entries =
            [turn, prepared_fact(&prepared), result_fact(&observed)].map(|fact| NewFact {
                key: format!("{id}-{}", fact.key),
                kind: fact.kind,
                payload: fact.payload,
            });
        log.append(&session_id, &entries, None).unwrap();
        lines.push(format!("tool\n{}", "earlier observation".repeat(500)));
        let summary = compactor.compact(&lines).await.unwrap();
        assert_eq!(summary.matches("解析 src/main.rs").count(), 1);
        assert!(summary.contains(&crate::content_digest::sha256_hex("original")));
        assert!(summary.contains(&crate::content_digest::sha256_hex(after)));
        let encoded_baseline = serde_json::to_string(&baseline.to_string_lossy()).unwrap();
        assert!(summary.contains(&encoded_baseline));
        assert_eq!(std::fs::read_to_string(&baseline).unwrap(), "original");
        log.append(
            &session_id,
            &[NewFact {
                kind: "compaction.done".into(),
                key: format!("{id}-compacted"),
                payload: json!({"summary":summary}),
            }],
            None,
        )
        .unwrap();
        lines = vec![format!("user\n{summary}")];
    }
}
