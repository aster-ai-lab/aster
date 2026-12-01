#![cfg(test)]

use super::*;
use aster_effect::{
    Fact, ToolAdmissionIdentityV1, ToolEffectObservationV1, ToolExecutionOutcome,
    ToolExecutionResultV1, ToolFileIdentityV1, ToolFileKind, ToolInvocationIdentityV1,
    ToolPathChangeV1, ToolPreparedV1, ToolRecoveryPolicy, TOOL_PREPARED_SCHEMA, TOOL_RESULT_SCHEMA,
};
use serde_json::json;

#[test]
fn goal_observation_retains_loss_reference_exit_and_verification_without_mutating_receipt() {
    let facts = receipt_pair(observation());
    let mut receipt: ToolExecutionResultV1 =
        serde_json::from_value(facts[2].payload["receipt"].clone()).unwrap();
    let report = crate::verification::VerificationReport::new(
        "host:original-check",
        vec![crate::verification::VerificationCheck::required(
            "original-check",
            "file",
            "Original check failed",
        )
        .with_status(crate::verification::VerificationStatus::Failed)],
    );
    let original = "original failed check output ".repeat(100);
    let preview = "original failed check output (preview)";
    let reference = "aster://tool-output/original-check";
    let metadata = crate::tools::attach_tool_result_evidence(
        Some(json!({
            "artifact":{"artifact_uri":reference},"verification_report":report,"verification_author":"host",
        })),
        &original,
        preview,
        crate::tools::ToolResultLossModeV1::BoundedPreview,
    );
    receipt.outcome = ToolExecutionOutcome::Failed;
    receipt.exit_code = Some(101);
    receipt.output = json!({"kind":FACT_TOOL_RESULT_KIND,"text":preview,"is_error":true,
        "exit_code":101,"metadata":metadata,"observation_digest":"immutable-meter-digest"})
    .to_string()
    .into();
    receipt.validate().unwrap();
    let before = receipt.clone();
    let value = goal_tool_observation("bash", &receipt).unwrap();
    assert_eq!(value["outcome"], "failed");
    assert_eq!(value["exit_code"], 101);
    assert_eq!(value["output"]["text"], preview);
    assert_eq!(
        value["output"]["metadata"]["verification_report"],
        json!(report)
    );
    assert_eq!(value["output_projection"]["loss_mode"], "bounded_preview");
    assert_eq!(value["output_projection"]["content_ref"], reference);
    assert_eq!(value["output_projection"]["original_bytes"], original.len());
    assert_eq!(value["output_projection"]["projected_bytes"], preview.len());
    assert!(value["output"]["observation_digest"].is_null());
    assert!(value["output"]["metadata"]["aster_tool_result_evidence"].is_null());
    assert_eq!(
        receipt, before,
        "presentation cannot mutate the bound original receipt"
    );
}

fn observation() -> ToolEffectObservationV1 {
    ToolEffectObservationV1::complete(vec![ToolPathChangeV1 {
        path: "source.txt".into(),
        before: Some(ToolFileIdentityV1 {
            kind: ToolFileKind::Missing,
            content_digest: None,
            mode: None,
        }),
        after: ToolFileIdentityV1 {
            kind: ToolFileKind::File,
            content_digest: Some(format!(
                "sha256:{}",
                crate::content_digest::sha256_hex("new bytes")
            )),
            mode: Some(0o644),
        },
    }])
}

fn fact(seq: u64, kind: &str, key: &str, payload: serde_json::Value) -> Fact {
    Fact {
        seq,
        kind: kind.into(),
        key: key.into(),
        cause: None,
        payload,
    }
}

fn receipt_pair(effects: ToolEffectObservationV1) -> Vec<Fact> {
    let args = aster_effect::tool_args_digest(&json!({"command":"fixture"})).unwrap();
    let prepared = ToolPreparedV1 {
        schema: TOOL_PREPARED_SCHEMA.into(),
        identity: ToolInvocationIdentityV1 {
            turn: 1,
            cycle: 0,
            tool_call_id: "current-tool".into(),
            batch_index: 0,
            admission: Some(ToolAdmissionIdentityV1 {
                run_id: "current-run".into(),
                thread_id: "current-session".into(),
                capability_binding_digest: args.clone(),
            }),
        },
        tool_name: "write".into(),
        original_args_digest: args.clone(),
        effective_args_digest: args,
        recovery: ToolRecoveryPolicy::NeverReplay,
        baseline: None,
    };
    let result = ToolExecutionResultV1 {
        schema: TOOL_RESULT_SCHEMA.into(),
        identity: prepared.identity.clone(),
        prepared_digest: prepared.digest().unwrap(),
        outcome: ToolExecutionOutcome::Succeeded,
        exit_code: Some(0),
        output: json!("done"),
        effects,
    };
    vec![
        fact(1, "aster.goal.slice.admitted", "slice", json!({})),
        fact(2, "tool.prepared", "prepared", json!({"prepared":prepared})),
        fact(
            3,
            "tool.result",
            "result",
            json!({"receipt":result,"toolCallId":"current-tool","ok":true,"output":"done"}),
        ),
    ]
}

fn progress(facts: &[Fact]) -> bool {
    goal_slice_made_progress(facts, 1, "current-session", "current-run")
}

#[test]
fn only_complete_known_workspace_identity_changes_are_progress() {
    assert!(progress(&receipt_pair(observation())));
    let mut same = observation();
    same.changes[0].before = Some(same.changes[0].after.clone());
    assert!(!progress(&receipt_pair(same)));
    let mut unknown = observation();
    unknown.changes[0].before = None;
    assert!(!progress(&receipt_pair(unknown)));
    assert!(!progress(&receipt_pair(ToolEffectObservationV1::complete(
        vec![]
    ))));
    assert!(!progress(&receipt_pair(
        ToolEffectObservationV1::incomplete("scan unavailable")
    )));
    let mut harness = observation();
    harness.changes[0].path = ".aster/session.json".into();
    assert!(!progress(&receipt_pair(harness)));
}

#[test]
fn a_foreign_or_later_slice_cannot_refresh_this_slice() {
    let facts = receipt_pair(observation());
    assert!(!goal_slice_made_progress(
        &facts,
        1,
        "other-session",
        "current-run"
    ));
    assert!(!goal_slice_made_progress(
        &facts,
        1,
        "current-session",
        "other-run"
    ));
    let mut current = receipt_pair(ToolEffectObservationV1::complete(vec![]));
    current.push(fact(
        4,
        "aster.goal.slice.admitted",
        "later-slice",
        json!({}),
    ));
    current.extend(facts.into_iter().skip(1).map(|mut fact| {
        fact.seq += 3;
        fact
    }));
    assert!(!progress(&current));
}

#[test]
fn mixed_capability_receipts_and_unsettled_outcomes_do_not_refresh_progress() {
    let mut facts = receipt_pair(ToolEffectObservationV1::complete(vec![]));
    let mut extra = receipt_pair(observation());
    let mut prepared: ToolPreparedV1 =
        serde_json::from_value(extra[1].payload["prepared"].clone()).unwrap();
    let mut result: ToolExecutionResultV1 =
        serde_json::from_value(extra[2].payload["receipt"].clone()).unwrap();
    prepared.identity.tool_call_id = "second-tool".into();
    prepared.identity.turn = 2;
    prepared
        .identity
        .admission
        .as_mut()
        .unwrap()
        .capability_binding_digest =
        aster_effect::tool_args_digest(&json!({"other_capability":true})).unwrap();
    result.identity = prepared.identity.clone();
    result.prepared_digest = prepared.digest().unwrap();
    extra[1] = fact(
        4,
        "tool.prepared",
        "prepared-2",
        json!({"prepared":prepared}),
    );
    extra[2] = fact(
        5,
        "tool.result",
        "result-2",
        json!({"receipt":result,"toolCallId":"second-tool","ok":true,"output":"done"}),
    );
    facts.extend(extra.into_iter().skip(1));
    assert!(!progress(&facts));
    let mut uncertain = receipt_pair(observation());
    uncertain.pop();
    assert!(!progress(&uncertain));
    let mut failed = receipt_pair(observation());
    failed[2].payload["receipt"]["outcome"] = json!("failed");
    failed[2].payload["receipt"]["exit_code"] = json!(7);
    assert!(
        progress(&failed),
        "an observed mutation does not depend on success status"
    );
}

#[test]
fn a_settled_background_mutation_must_belong_to_the_current_run() {
    let mut facts = receipt_pair(ToolEffectObservationV1::complete(vec![]));
    let mut result: ToolExecutionResultV1 =
        serde_json::from_value(facts[2].payload["receipt"].clone()).unwrap();
    result
        .effects
        .unresolved_external_operations
        .push("workspace-child:child-one".into());
    result.output = json!(serde_json::json!({
        "kind":"aster.fact_tool_result", "text":"accepted", "is_error":false,
        "images":[], "workspace_child":"child-one",
        "metadata":{"workspace_child":"child-one", "source_run":"current-run", "run":"effect-run"}
    })
    .to_string());
    facts[2].payload["receipt"] = serde_json::to_value(result).unwrap();
    facts.push(fact(
        4,
        "background.output",
        "bg:child-one:2",
        json!({
            "event":"exited", "task_id":"child-one", "workspace_child":"child-one",
            "changed_paths":["source.txt"], "observation_incomplete":false,
            "output_complete":true, "exit_code":0, "cancelled":false, "timed_out":false,
            "disposition":"completed", "process_settled":true,
            "execution_future_released":true, "output_facts_retained":true,
            "process_settlement_basis":"execution_returned", "source_run":"current-run",
            "run":"effect-run", "effects":observation()
        }),
    ));
    assert!(progress(&facts));
    facts[3].payload["source_run"] = json!("other-run");
    assert!(!progress(&facts));
    facts[3].payload["source_run"] = json!("current-run");
    facts[3].payload["process_settled"] = json!(false);
    assert!(!progress(&facts));
}

#[test]
fn verified_goal_evidence_accepts_a_long_stage_and_still_bounds_larger_input() {
    for (bytes, admitted) in [(48 * 1024, true), (70 * 1024, false)] {
        let mut facts = receipt_pair(observation());
        let mut receipt: ToolExecutionResultV1 =
            serde_json::from_value(facts[2].payload["receipt"].clone()).unwrap();
        let mut ledger = crate::harness_loop::MutationLedger::default();
        ledger.observe_tool_receipt("write", &receipt);
        let report = crate::verification::VerificationReport::new(
            "current-run",
            vec![crate::verification::VerificationCheck::required(
                "original-check",
                "source.txt",
                "Original check passes on the current source",
            )
            .with_status(crate::verification::VerificationStatus::Passed)],
        )
        .with_effect_digest(ledger.digest());
        receipt.output = json!({"kind":FACT_TOOL_RESULT_KIND,"text":"x".repeat(bytes),"is_error":false,"exit_code":0,"metadata":{"verification_report":report,"verification_author":"host"}}).to_string().into();
        facts[2].payload["receipt"] = json!(receipt);
        let before = facts.clone();
        let evidence =
            evidence_for_goal_step(&facts, 1, "current-session", "current-run", None, None);
        assert_eq!(evidence.is_some(), admitted, "source bytes={bytes}");
        if let Some((reports, evidence, _)) = evidence {
            assert!(evidence.len() > 32 * 1024 && evidence.len() <= 64 * 1024);
            assert!(VerificationSummary::from_reports(&reports).supports_goal_achievement());
            let projected: serde_json::Value = serde_json::from_str(&evidence).unwrap();
            assert_eq!(
                projected[0]["output"]["text"].as_str().unwrap().len(),
                bytes
            );
        }
        assert_eq!(facts, before, "projection cannot mutate original receipts");
    }
}

#[test]
fn multi_receipt_stage_strips_duplicate_metadata_and_selects_bounded_sources_fail_closed() {
    let args = aster_effect::tool_args_digest(&json!({"command":"fixture"})).unwrap();
    let mk_pair = |seq_base: u64,
                   tool: &str,
                   call_id: &str,
                   effects: ToolEffectObservationV1,
                   output: serde_json::Value|
     -> (Fact, Fact) {
        let prepared = ToolPreparedV1 {
            schema: TOOL_PREPARED_SCHEMA.into(),
            identity: ToolInvocationIdentityV1 {
                turn: 1,
                cycle: seq_base,
                tool_call_id: call_id.into(),
                batch_index: 0,
                admission: Some(ToolAdmissionIdentityV1 {
                    run_id: "current-run".into(),
                    thread_id: "current-session".into(),
                    capability_binding_digest: args.clone(),
                }),
            },
            tool_name: tool.into(),
            original_args_digest: args.clone(),
            effective_args_digest: args.clone(),
            recovery: ToolRecoveryPolicy::NeverReplay,
            baseline: None,
        };
        let result = ToolExecutionResultV1 {
            schema: TOOL_RESULT_SCHEMA.into(),
            identity: prepared.identity.clone(),
            prepared_digest: prepared.digest().unwrap(),
            outcome: ToolExecutionOutcome::Succeeded,
            exit_code: Some(0),
            output: output.to_string().into(),
            effects,
        };
        (
            fact(
                seq_base,
                "tool.prepared",
                &format!("p-{seq_base}"),
                json!({"prepared": prepared}),
            ),
            fact(
                seq_base + 1,
                "tool.result",
                &format!("r-{seq_base}"),
                json!({"receipt": result}),
            ),
        )
    };

    let mut facts = vec![fact(1, "aster.goal.slice.admitted", "slice", json!({}))];
    // 1. Five large read-only exploration receipts (~12 KiB each = ~60 KiB).
    for idx in 0..5 {
        let (p, r) = mk_pair(
            2 + idx * 2,
            "read",
            &format!("read-{idx}"),
            ToolEffectObservationV1::complete(vec![]),
            json!({
                "kind": FACT_TOOL_RESULT_KIND,
                "text": "r".repeat(12 * 1024),
                "is_error": false,
                "exit_code": 0,
                "metadata": {"aster_read_text_layout_v1": {"lines": 100}}
            }),
        );
        facts.push(p);
        facts.push(r);
    }
    // 2. One edit receipt carrying large duplicate `before`/`after` metadata (~52 KiB)
    //    which would blow past 64 KiB if not stripped in the judge projection.
    let (edit_p, edit_r) = mk_pair(
        20,
        "edit",
        "edit-1",
        observation(),
        json!({
            "kind": FACT_TOOL_RESULT_KIND,
            "text": "Edited source.txt",
            "is_error": false,
            "exit_code": 0,
            "metadata": {
                "file_path": "source.txt",
                "before": "b".repeat(26 * 1024),
                "after": "a".repeat(26 * 1024),
            }
        }),
    );
    let edit_receipt: ToolExecutionResultV1 =
        serde_json::from_value(edit_r.payload["receipt"].clone()).unwrap();
    facts.push(edit_p);
    facts.push(edit_r);

    // 3. One verification receipt bound to the edit ledger digest, plus duplicate bash streams.
    let mut ledger = crate::harness_loop::MutationLedger::default();
    ledger.observe_tool_receipt("edit", &edit_receipt);
    let report = crate::verification::VerificationReport::new(
        "verifier:stage-1",
        vec![crate::verification::VerificationCheck::required(
            "verifier:stage-1",
            "verifier",
            "Passed",
        )
        .with_status(crate::verification::VerificationStatus::Passed)],
    )
    .with_effect_digest(ledger.digest());
    let (bash_p, bash_r) = mk_pair(
        30,
        "bash",
        "bash-verify",
        ToolEffectObservationV1::complete(vec![]),
        json!({
            "kind": FACT_TOOL_RESULT_KIND,
            "text": "all checks passed\n".repeat(400),
            "is_error": false,
            "exit_code": 0,
            "metadata": {
                "output": "all checks passed\n".repeat(400),
                "shell_output_streams": {"stdout": "all checks passed\n".repeat(400)},
                "verification_report": report,
                "verification_author": "verifier",
            }
        }),
    );
    facts.push(bash_p);
    facts.push(bash_r);

    let before = facts.clone();
    let (reports, evidence, mutated) =
        evidence_for_goal_step(&facts, 1, "current-session", "current-run", None, None)
            .expect("multi-receipt stage with bounded selection must succeed");
    assert!(mutated);
    assert!(
        evidence.len() <= 64 * 1024,
        "evidence_len={}",
        evidence.len()
    );
    assert!(VerificationSummary::from_reports(&reports).supports_goal_achievement());
    let projected: serde_json::Value = serde_json::from_str(&evidence).unwrap();
    let receipts = projected["tool_receipts"].as_array().unwrap();
    assert!(
        receipts.iter().any(|item| item["tool_call_id"] == "edit-1"),
        "mandatory mutation receipt must be kept"
    );
    assert!(
        receipts
            .iter()
            .any(|item| item["tool_call_id"] == "bash-verify"),
        "mandatory verification receipt must be kept"
    );
    let edit_obs = receipts
        .iter()
        .find(|item| item["tool_call_id"] == "edit-1")
        .unwrap();
    assert!(edit_obs["output"]["metadata"].get("before").is_none());
    assert!(edit_obs["output"]["metadata"].get("after").is_none());
    let omitted = &projected["omitted_supporting_receipts"];
    assert!(omitted["count"].as_u64().unwrap() >= 1);
    assert!(!omitted["tool_call_ids"].as_array().unwrap().is_empty());
    assert_eq!(facts, before, "original facts must stay immutable");
}

#[test]
fn evaluate_goal_step_evidence_returns_typed_rejection_reasons() {
    // 1. No tool receipts in run
    let no_receipts = vec![fact(
        1,
        "run.started",
        "start",
        json!({"run":"current-run"}),
    )];
    assert_eq!(
        evaluate_goal_step_evidence(
            &no_receipts,
            1,
            "current-session",
            "current-run",
            None,
            None
        )
        .unwrap_err(),
        GoalEvidenceRejection::NoToolReceipts
    );

    // 2a. Non-fact-tool-result output refuses as InvalidAdmissionBinding
    let raw_output = receipt_pair(observation());
    assert_eq!(
        evaluate_goal_step_evidence(&raw_output, 1, "current-session", "current-run", None, None)
            .unwrap_err(),
        GoalEvidenceRejection::InvalidAdmissionBinding
    );

    // 2b. Mutation with valid fact tool output but without any verification report
    let mut unverified = receipt_pair(observation());
    let mut unverified_receipt: ToolExecutionResultV1 =
        serde_json::from_value(unverified[2].payload["receipt"].clone()).unwrap();
    unverified_receipt.output = json!({
        "kind": FACT_TOOL_RESULT_KIND,
        "text": "wrote file",
        "is_error": false,
        "exit_code": 0,
        "metadata": {}
    })
    .to_string()
    .into();
    unverified[2].payload["receipt"] = json!(unverified_receipt);
    assert_eq!(
        evaluate_goal_step_evidence(&unverified, 1, "current-session", "current-run", None, None)
            .unwrap_err(),
        GoalEvidenceRejection::MissingVerificationReport
    );

    // 3. Failing verification report
    let mut failed_facts = receipt_pair(observation());
    let mut failed_receipt: ToolExecutionResultV1 =
        serde_json::from_value(failed_facts[2].payload["receipt"].clone()).unwrap();
    let mut ledger = crate::harness_loop::MutationLedger::default();
    ledger.observe_tool_receipt("write", &failed_receipt);
    let failed_report = crate::verification::VerificationReport::new(
        "current-run",
        vec![crate::verification::VerificationCheck::required(
            "unit-tests",
            "source.txt",
            "Tests fail",
        )
        .with_status(crate::verification::VerificationStatus::Failed)],
    )
    .with_effect_digest(ledger.digest());
    failed_receipt.output = json!({
        "kind": FACT_TOOL_RESULT_KIND,
        "text": "test failure",
        "is_error": false,
        "exit_code": 0,
        "metadata": {"verification_report": failed_report, "verification_author": "host"}
    })
    .to_string()
    .into();
    failed_facts[2].payload["receipt"] = json!(failed_receipt);
    assert_eq!(
        evaluate_goal_step_evidence(
            &failed_facts,
            1,
            "current-session",
            "current-run",
            None,
            None
        )
        .unwrap_err(),
        GoalEvidenceRejection::VerificationFailed
    );

    // 4. Stale / unbound verification report digest
    let mut stale_facts = receipt_pair(observation());
    let mut stale_receipt: ToolExecutionResultV1 =
        serde_json::from_value(stale_facts[2].payload["receipt"].clone()).unwrap();
    let stale_report = crate::verification::VerificationReport::new(
        "current-run",
        vec![crate::verification::VerificationCheck::required(
            "unit-tests",
            "source.txt",
            "Passed on older state",
        )
        .with_status(crate::verification::VerificationStatus::Passed)],
    )
    .with_effect_digest("sha256:0000000000000000000000000000000000000000000000000000000000000000");
    stale_receipt.output = json!({
        "kind": FACT_TOOL_RESULT_KIND,
        "text": "ok",
        "is_error": false,
        "exit_code": 0,
        "metadata": {"verification_report": stale_report, "verification_author": "host"}
    })
    .to_string()
    .into();
    stale_facts[2].payload["receipt"] = json!(stale_receipt);
    assert_eq!(
        evaluate_goal_step_evidence(
            &stale_facts,
            1,
            "current-session",
            "current-run",
            None,
            None
        )
        .unwrap_err(),
        GoalEvidenceRejection::UnboundMutations
    );

    // 5. Oversized mandatory evidence
    let mut oversized_facts = receipt_pair(observation());
    let mut oversized_receipt: ToolExecutionResultV1 =
        serde_json::from_value(oversized_facts[2].payload["receipt"].clone()).unwrap();
    let passed_report = crate::verification::VerificationReport::new(
        "current-run",
        vec![crate::verification::VerificationCheck::required(
            "unit-tests",
            "source.txt",
            "Passed",
        )
        .with_status(crate::verification::VerificationStatus::Passed)],
    )
    .with_effect_digest(ledger.digest());
    oversized_receipt.output = json!({
        "kind": FACT_TOOL_RESULT_KIND,
        "text": "x".repeat(70 * 1024),
        "is_error": false,
        "exit_code": 0,
        "metadata": {"verification_report": passed_report, "verification_author": "host"}
    })
    .to_string()
    .into();
    oversized_facts[2].payload["receipt"] = json!(oversized_receipt);
    let oversized_err = evaluate_goal_step_evidence(
        &oversized_facts,
        1,
        "current-session",
        "current-run",
        None,
        None,
    )
    .unwrap_err();
    assert_eq!(oversized_err, GoalEvidenceRejection::EvidenceOversized);
    assert_eq!(oversized_err.code(), "evidence_oversized");
    assert!(!oversized_err.feedback_criterion().is_empty());
}

#[test]
fn evaluate_goal_step_evidence_aligns_ledger_with_prior_unsettled_mutations() {
    let args = aster_effect::tool_args_digest(&json!({"command":"fixture"})).unwrap();
    let make_change = |path: &str, content: &str| ToolPathChangeV1 {
        path: path.into(),
        before: Some(ToolFileIdentityV1 {
            kind: ToolFileKind::Missing,
            content_digest: None,
            mode: None,
        }),
        after: ToolFileIdentityV1 {
            kind: ToolFileKind::File,
            content_digest: Some(format!(
                "sha256:{}",
                crate::content_digest::sha256_hex(content)
            )),
            mode: Some(0o644),
        },
    };
    let prior_prepared = ToolPreparedV1 {
        schema: TOOL_PREPARED_SCHEMA.into(),
        identity: ToolInvocationIdentityV1 {
            turn: 1,
            cycle: 0,
            tool_call_id: "prior-write".into(),
            batch_index: 0,
            admission: Some(ToolAdmissionIdentityV1 {
                run_id: "prior-run".into(),
                thread_id: "current-session".into(),
                capability_binding_digest: args.clone(),
            }),
        },
        tool_name: "write".into(),
        original_args_digest: args.clone(),
        effective_args_digest: args.clone(),
        recovery: ToolRecoveryPolicy::NeverReplay,
        baseline: None,
    };
    let prior_result = ToolExecutionResultV1 {
        schema: TOOL_RESULT_SCHEMA.into(),
        identity: prior_prepared.identity.clone(),
        prepared_digest: prior_prepared.digest().unwrap(),
        outcome: ToolExecutionOutcome::Succeeded,
        exit_code: Some(0),
        output: json!({
            "kind": FACT_TOOL_RESULT_KIND,
            "text": "wrote prior.txt",
            "is_error": false,
            "exit_code": 0,
            "metadata": {
                "verification_report": crate::verification::VerificationReport::new(
                    "prior-run",
                    vec![crate::verification::VerificationCheck::required(
                        "prior-check",
                        "prior.txt",
                        "Passed in prior run",
                    )
                    .with_status(crate::verification::VerificationStatus::Passed)],
                ),
                "verification_author": "host"
            }
        })
        .to_string()
        .into(),
        effects: ToolEffectObservationV1::complete(vec![make_change("prior.txt", "prior bytes")]),
    };

    let current_prepared = ToolPreparedV1 {
        schema: TOOL_PREPARED_SCHEMA.into(),
        identity: ToolInvocationIdentityV1 {
            turn: 2,
            cycle: 0,
            tool_call_id: "current-write".into(),
            batch_index: 0,
            admission: Some(ToolAdmissionIdentityV1 {
                run_id: "current-run".into(),
                thread_id: "current-session".into(),
                capability_binding_digest: args.clone(),
            }),
        },
        tool_name: "write".into(),
        original_args_digest: args.clone(),
        effective_args_digest: args.clone(),
        recovery: ToolRecoveryPolicy::NeverReplay,
        baseline: None,
    };
    let current_effects =
        ToolEffectObservationV1::complete(vec![make_change("source.txt", "current bytes")]);
    let mut combined_ledger = crate::harness_loop::MutationLedger::default();
    combined_ledger.observe_tool_receipt("write", &prior_result);

    let mut current_result_stub = ToolExecutionResultV1 {
        schema: TOOL_RESULT_SCHEMA.into(),
        identity: current_prepared.identity.clone(),
        prepared_digest: current_prepared.digest().unwrap(),
        outcome: ToolExecutionOutcome::Succeeded,
        exit_code: Some(0),
        output: json!({
            "kind": FACT_TOOL_RESULT_KIND,
            "text": "wrote source.txt",
            "is_error": false,
            "exit_code": 0,
            "metadata": {}
        })
        .to_string()
        .into(),
        effects: current_effects.clone(),
    };
    combined_ledger.observe_tool_receipt("write", &current_result_stub);
    let mut slice_only_ledger = crate::harness_loop::MutationLedger::default();
    slice_only_ledger.observe_tool_receipt("write", &current_result_stub);
    assert_ne!(combined_ledger.digest(), slice_only_ledger.digest());

    // 1. Report stamped with the full unsettled surface.ledger digest (prior + current) passes.
    let combined_report = crate::verification::VerificationReport::new(
        "current-run",
        vec![crate::verification::VerificationCheck::required(
            "suite",
            "workspace",
            "Verified combined unsettled workspace state",
        )
        .with_status(crate::verification::VerificationStatus::Passed)],
    )
    .with_effect_digest(combined_ledger.digest());
    let mut combined_result = current_result_stub.clone();
    combined_result.output = json!({
        "kind": FACT_TOOL_RESULT_KIND,
        "text": "verified",
        "is_error": false,
        "exit_code": 0,
        "metadata": {
            "verification_report": combined_report,
            "verification_author": "host"
        }
    })
    .to_string()
    .into();
    let facts_combined = vec![
        fact(1, "aster.goal.slice.admitted", "slice-prior", json!({})),
        fact(
            2,
            "tool.prepared",
            "prior-prep",
            json!({"prepared": prior_prepared}),
        ),
        fact(
            3,
            "tool.result",
            "prior-res",
            json!({"receipt": prior_result}),
        ),
        fact(4, "aster.goal.slice.admitted", "slice-current", json!({})),
        fact(
            5,
            "tool.prepared",
            "cur-prep",
            json!({"prepared": current_prepared}),
        ),
        fact(
            6,
            "tool.result",
            "cur-res",
            json!({"receipt": combined_result}),
        ),
    ];
    let (reports, evidence, mutated) = evaluate_goal_step_evidence(
        &facts_combined,
        4,
        "current-session",
        "current-run",
        None,
        None,
    )
    .expect("combined surface ledger digest must be accepted");
    assert_eq!(reports.len(), 1);
    assert!(mutated);
    assert!(evidence.contains("current-write"));
    assert!(!evidence.contains("prior-write"));

    // 2. Report stamped only with slice-local digest (missing prior unsettled file) fails closed.
    let partial_report = crate::verification::VerificationReport::new(
        "current-run",
        vec![crate::verification::VerificationCheck::required(
            "suite",
            "source.txt",
            "Verified only current file",
        )
        .with_status(crate::verification::VerificationStatus::Passed)],
    )
    .with_effect_digest(slice_only_ledger.digest());
    let mut partial_result = current_result_stub.clone();
    partial_result.output = json!({
        "kind": FACT_TOOL_RESULT_KIND,
        "text": "partial",
        "is_error": false,
        "exit_code": 0,
        "metadata": {
            "verification_report": partial_report,
            "verification_author": "host"
        }
    })
    .to_string()
    .into();
    let mut facts_partial = facts_combined.clone();
    facts_partial[5] = fact(
        6,
        "tool.result",
        "cur-res",
        json!({"receipt": partial_result}),
    );
    assert_eq!(
        evaluate_goal_step_evidence(
            &facts_partial,
            4,
            "current-session",
            "current-run",
            None,
            None,
        )
        .unwrap_err(),
        GoalEvidenceRejection::UnboundMutations
    );

    // 3. Prior run's passing report is never inherited when current run emits no report.
    current_result_stub.output = json!({
        "kind": FACT_TOOL_RESULT_KIND,
        "text": "no report in current run",
        "is_error": false,
        "exit_code": 0,
        "metadata": {}
    })
    .to_string()
    .into();
    let mut facts_no_current_report = facts_combined.clone();
    facts_no_current_report[5] = fact(
        6,
        "tool.result",
        "cur-res",
        json!({"receipt": current_result_stub}),
    );
    assert_eq!(
        evaluate_goal_step_evidence(
            &facts_no_current_report,
            4,
            "current-session",
            "current-run",
            None,
            None,
        )
        .unwrap_err(),
        GoalEvidenceRejection::MissingVerificationReport
    );

    // 4. Prior unresolved tool.prepared without terminal receipt still fails closed.
    let mut facts_prior_unresolved = facts_combined;
    facts_prior_unresolved.remove(2); // drop prior tool.result
    assert_eq!(
        evaluate_goal_step_evidence(
            &facts_prior_unresolved,
            4,
            "current-session",
            "current-run",
            None,
            None,
        )
        .unwrap_err(),
        GoalEvidenceRejection::UnsettledEffects
    );
}
