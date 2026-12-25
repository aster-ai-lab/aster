use super::*;
use crate::fact_control::receipts::fold_debt;
use crate::fact_control::thread_for_session;
use aster_effect::{
    Fact, ToolEffectObservationV1, ToolExecutionOutcome, ToolExecutionResultV1,
    ToolInvocationIdentityV1, ToolPreparedV1, ToolRecoveryPolicy, TOOL_PREPARED_SCHEMA,
    TOOL_RESULT_SCHEMA,
};
use serde_json::json;

fn digest(seed: &str) -> String {
    format!(
        "sha256:{}",
        crate::content_digest::sha256_hex(seed.as_bytes())
    )
}

fn fact_with_seq(seq: u64, new: NewFact) -> Fact {
    Fact {
        seq,
        kind: new.kind,
        key: new.key,
        payload: new.payload,
        cause: None,
    }
}

fn prepared_fact(seq: u64, turn: u64, call_id: &str) -> (ToolPreparedV1, Fact) {
    let args_digest = aster_effect::tool_args_digest(&json!({"command": "write"})).unwrap();
    let prepared = ToolPreparedV1 {
        schema: TOOL_PREPARED_SCHEMA.into(),
        identity: ToolInvocationIdentityV1 {
            turn,
            cycle: 0,
            batch_index: 0,
            tool_call_id: call_id.into(),
            admission: None,
        },
        tool_name: "bash".into(),
        original_args_digest: args_digest.clone(),
        effective_args_digest: args_digest,
        recovery: ToolRecoveryPolicy::NeverReplay,
        baseline: None,
    };
    let key = prepared.identity.key().unwrap();
    let fact = Fact {
        seq,
        kind: "tool.prepared".into(),
        key: format!("prepared:{key}"),
        payload: json!({ "prepared": prepared }),
        cause: None,
    };
    (prepared, fact)
}

fn unknown_result_fact(seq: u64, prepared: &ToolPreparedV1) -> Fact {
    let result = ToolExecutionResultV1 {
        schema: TOOL_RESULT_SCHEMA.into(),
        identity: prepared.identity.clone(),
        prepared_digest: prepared.digest().unwrap(),
        outcome: ToolExecutionOutcome::Unknown,
        exit_code: None,
        output: json!("interrupted"),
        effects: ToolEffectObservationV1::incomplete("interrupted"),
    };
    let key = prepared.identity.key().unwrap();
    Fact {
        seq,
        kind: "tool.result".into(),
        key: format!("result:{key}"),
        payload: json!({ "receipt": result }),
        cause: None,
    }
}

#[test]
fn valid_reconciliation_clears_prior_obligations_but_not_later_ones() {
    let session_id = "sess-reconcile";
    let thread = thread_for_session(session_id);
    let (prep1, f1) = prepared_fact(1, 1, "call-1");
    let f2 = unknown_result_fact(2, &prep1);
    let key1 = prep1.identity.key().unwrap();

    let rec = EffectReconciledV1::new(
        session_id,
        &thread,
        vec![key1.clone()],
        digest("workspace-after-review"),
        1_700_000_000_000,
    )
    .unwrap();
    let f3 = fact_with_seq(3, rec.into_fact().unwrap());

    let debt = fold_debt(&[f1.clone(), f2.clone(), f3.clone()]);
    assert!(!debt.integrity_invalid);
    assert!(
        debt.unresolved.is_empty(),
        "reconciled obligation must clear: {:?}",
        debt.unresolved
    );

    // A later unresolved invocation after reconciliation stays locked.
    let (prep2, f4) = prepared_fact(4, 2, "call-2");
    let key2 = prep2.identity.key().unwrap();
    let debt_after = fold_debt(&[f1, f2, f3, f4]);
    assert!(debt_after.unresolved.contains(&key2));
    assert!(!debt_after.unresolved.contains(&key1));
}

#[test]
fn reconciliation_fact_with_tampered_key_or_unknown_action_fails_closed() {
    let session_id = "sess-tamper";
    let thread = thread_for_session(session_id);
    let (prep, f1) = prepared_fact(1, 1, "call-1");
    let key = prep.identity.key().unwrap();

    let rec = EffectReconciledV1::new(
        session_id,
        &thread,
        vec![key.clone()],
        digest("workspace"),
        123,
    )
    .unwrap();
    let mut bad_key = fact_with_seq(2, rec.into_fact().unwrap());
    bad_key.key = "effect-reconciled:forged".into();

    let debt = fold_debt(&[f1.clone(), bad_key]);
    assert!(debt.integrity_invalid);
    assert!(debt.unresolved.contains(&key));

    let bad_action = Fact {
        seq: 2,
        kind: EFFECT_RECONCILED_FACT_KIND.into(),
        key: "effect-reconciled:any".into(),
        payload: json!({
            "schema": EFFECT_RECONCILED_SCHEMA,
            "session_id": session_id,
            "thread_id": thread,
            "operator_action": "model_self_waive",
            "reconciled_obligations": [key],
            "workspace_digest": digest("workspace"),
            "reconciled_at_ms": 123,
        }),
        cause: None,
    };
    assert!(EffectReconciledV1::validate_stored_fact(&bad_action).is_err());
    let debt2 = fold_debt(&[f1, bad_action]);
    assert!(debt2.integrity_invalid);
}

#[test]
fn reconciliation_cannot_preempt_future_obligation_with_same_key() {
    let session_id = "sess-order";
    let thread = thread_for_session(session_id);
    let (prep, f2) = prepared_fact(2, 1, "call-1");
    let key = prep.identity.key().unwrap();
    let rec = EffectReconciledV1::new(
        session_id,
        &thread,
        vec![key.clone()],
        digest("workspace"),
        10,
    )
    .unwrap();
    let f1 = fact_with_seq(1, rec.into_fact().unwrap());
    let debt = fold_debt(&[f1, f2]);
    assert!(debt.unresolved.contains(&key));
}
