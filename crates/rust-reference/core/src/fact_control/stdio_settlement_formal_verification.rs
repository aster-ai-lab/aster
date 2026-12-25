//! Exhaustive state-space formal verification of `AcpStdioToolSettlement.tla` (#375).
//!
//! Performs full BFS over the finite ACP stdio disconnect / reconnect state
//! machine and cross-checks durable fact-log inspection + reconciliation
//! directly against production `inspect_interrupted_turn_from_facts`,
//! `inspect_unresolved_effect_obligations_from_facts`, and
//! `append_effect_reconciled`.

use super::{
    append_effect_reconciled, inspect_interrupted_turn_from_facts,
    inspect_unresolved_effect_obligations_from_facts, thread_for_session, InterruptedTurnState,
};
use aster_effect::{
    FileLog, LogStore, ModelDecision, NewFact, ToolCall, ToolEffectObservationV1,
    ToolExecutionOutcome, ToolExecutionResultV1, ToolInvocationIdentityV1, ToolPreparedV1,
    ToolRecoveryPolicy, TOOL_PREPARED_SCHEMA, TOOL_RESULT_SCHEMA,
};
use std::collections::{HashSet, VecDeque};

const CANCEL_SETTLE_BUDGET: u8 = 2;
const STDIO_CLOSE_TIMEOUT: u8 = 4;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum ProcState {
    Running,
    Closing,
    Dead,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum ToolPhase {
    None,
    Prepared,
    Executing,
    ResultCancelled,
    ResultOk,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum PromptOutcome {
    None,
    Ok,
    ToolEffectUnresolved,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
struct ModelState {
    proc_state: ProcState,
    tool_phase: ToolPhase,
    exec_count: u8,
    close_elapsed: u8,
    reconciled: bool,
    loaded_unresolved_flag: bool,
    loaded_obligations_count: u8,
    last_prompt_outcome: PromptOutcome,
}

impl ModelState {
    fn init() -> Self {
        Self {
            proc_state: ProcState::Running,
            tool_phase: ToolPhase::None,
            exec_count: 0,
            close_elapsed: 0,
            reconciled: false,
            loaded_unresolved_flag: false,
            loaded_obligations_count: 0,
            last_prompt_outcome: PromptOutcome::None,
        }
    }

    fn has_open_obligation(&self) -> bool {
        matches!(self.tool_phase, ToolPhase::Prepared | ToolPhase::Executing) && !self.reconciled
    }

    fn check_invariants(&self) {
        // 1. BudgetMonotonic
        const {
            assert!(STDIO_CLOSE_TIMEOUT > CANCEL_SETTLE_BUDGET);
        }
        // 2. NeverReplayed
        assert!(
            self.exec_count <= 1,
            "never_replay tool was executed more than once: {self:?}"
        );
        // 3. OpenObligationRefusesPrompt
        if self.has_open_obligation() {
            assert_ne!(
                self.last_prompt_outcome,
                PromptOutcome::Ok,
                "prompt succeeded while open obligation existed: {self:?}"
            );
        }
        // 4. LoadSurfacesExactObligations
        assert_eq!(
            self.loaded_unresolved_flag,
            self.loaded_obligations_count == 1,
            "load flag and obligation count diverged: {self:?}"
        );
        // 5. CleanCloseLeavesNoObligation
        if self.tool_phase == ToolPhase::ResultCancelled {
            assert!(
                !self.has_open_obligation(),
                "graceful cancelled tool.result must leave zero open obligations: {self:?}"
            );
        }
    }

    fn successors(&self) -> Vec<Self> {
        let mut next = Vec::new();

        // PrepareNeverReplay
        if self.proc_state == ProcState::Running && self.tool_phase == ToolPhase::None {
            let mut s = *self;
            s.tool_phase = ToolPhase::Prepared;
            next.push(s);
        }

        // BeginExecuteNeverReplay
        if self.proc_state == ProcState::Running
            && self.tool_phase == ToolPhase::Prepared
            && self.exec_count == 0
        {
            let mut s = *self;
            s.tool_phase = ToolPhase::Executing;
            s.exec_count += 1;
            next.push(s);
        }

        // CompleteNormally
        if self.proc_state == ProcState::Running && self.tool_phase == ToolPhase::Executing {
            let mut s = *self;
            s.tool_phase = ToolPhase::ResultOk;
            next.push(s);
        }

        // GracefulStdioEof
        if self.proc_state == ProcState::Running && self.tool_phase == ToolPhase::Executing {
            let mut s = *self;
            s.proc_state = ProcState::Closing;
            s.close_elapsed = 0;
            next.push(s);
        }

        // CloseTick
        if self.proc_state == ProcState::Closing && self.close_elapsed < STDIO_CLOSE_TIMEOUT {
            let mut s = *self;
            s.close_elapsed += 1;
            if s.close_elapsed >= CANCEL_SETTLE_BUDGET {
                s.tool_phase = ToolPhase::ResultCancelled;
                s.proc_state = ProcState::Dead;
            }
            next.push(s);
        }

        // HardCrashSigkill
        if matches!(self.proc_state, ProcState::Running | ProcState::Closing)
            && matches!(self.tool_phase, ToolPhase::Prepared | ToolPhase::Executing)
        {
            let mut s = *self;
            s.proc_state = ProcState::Dead;
            next.push(s);
        }

        // ReconnectLoadSession
        if self.proc_state == ProcState::Dead {
            let mut s = *self;
            s.proc_state = ProcState::Running;
            let open = self.has_open_obligation();
            s.loaded_unresolved_flag = open;
            s.loaded_obligations_count = u8::from(open);
            next.push(s);
        }

        // SendPromptAfterReconnect
        if self.proc_state == ProcState::Running
            && matches!(
                self.tool_phase,
                ToolPhase::Prepared
                    | ToolPhase::Executing
                    | ToolPhase::ResultCancelled
                    | ToolPhase::ResultOk
            )
        {
            let mut s = *self;
            s.last_prompt_outcome = if self.has_open_obligation() {
                PromptOutcome::ToolEffectUnresolved
            } else {
                PromptOutcome::Ok
            };
            next.push(s);
        }

        // HostReconcileEffects
        if self.proc_state == ProcState::Running && self.has_open_obligation() {
            let mut s = *self;
            s.reconciled = true;
            next.push(s);
        }

        next
    }
}

#[test]
fn exhaustive_acp_stdio_tool_settlement_bfs_preserves_all_invariants() {
    let mut visited = HashSet::new();
    let mut queue = VecDeque::new();
    let init = ModelState::init();
    visited.insert(init);
    queue.push_back(init);

    let mut graceful_close_reconnected_ok = false;
    let mut hard_crash_reconciled_ok = false;

    while let Some(state) = queue.pop_front() {
        state.check_invariants();
        if state.tool_phase == ToolPhase::ResultCancelled
            && state.proc_state == ProcState::Running
            && !state.loaded_unresolved_flag
            && state.loaded_obligations_count == 0
            && state.last_prompt_outcome == PromptOutcome::Ok
        {
            graceful_close_reconnected_ok = true;
        }
        if state.tool_phase == ToolPhase::Executing
            && state.reconciled
            && state.proc_state == ProcState::Running
            && state.last_prompt_outcome == PromptOutcome::Ok
        {
            hard_crash_reconciled_ok = true;
        }
        for succ in state.successors() {
            if visited.insert(succ) {
                queue.push_back(succ);
            }
        }
    }

    assert!(
        visited.len() >= 30,
        "expected full reachable state graph, got {}",
        visited.len()
    );
    assert!(
        graceful_close_reconnected_ok,
        "graceful stdio EOF path must reach clean reconnect + prompt ok"
    );
    assert!(
        hard_crash_reconciled_ok,
        "hard crash path must reach explicit host reconciliation + prompt ok"
    );
}

#[test]
fn fact_log_projection_matches_formal_model_for_cancelled_vs_orphan_never_replay() {
    let temp = tempfile::tempdir().expect("tempdir");
    let session_id = "stdio-formal-session";
    let thread = thread_for_session(session_id);
    let log = FileLog::open(temp.path().join("log")).expect("open log");
    let writer = log.try_writer_fence().expect("writer fence");

    let call = ToolCall {
        id: "call-never-replay-1".into(),
        name: "bash".into(),
        args: serde_json::json!({ "command": "sleep 30" }),
        needs_confirmation: false,
        text: None,
        reasoning: None,
    };
    let args_digest = aster_effect::tool_args_digest(&call.args).expect("args digest");
    let prepared = ToolPreparedV1 {
        schema: TOOL_PREPARED_SCHEMA.into(),
        identity: ToolInvocationIdentityV1 {
            turn: 1,
            cycle: 0,
            tool_call_id: call.id.clone(),
            batch_index: 0,
            admission: None,
        },
        tool_name: "bash".into(),
        original_args_digest: args_digest.clone(),
        effective_args_digest: args_digest,
        recovery: ToolRecoveryPolicy::NeverReplay,
        baseline: None,
    };
    let prepared_key = prepared.identity.key().expect("key");
    let prepared_fact = NewFact {
        kind: "tool.prepared".into(),
        key: format!("prepared:{prepared_key}"),
        payload: serde_json::json!({ "prepared": prepared }),
    };
    let mut model_turn_payload = serde_json::to_value(ModelDecision::Tool {
        call: call.clone(),
        also: Vec::new(),
    })
    .expect("model turn json");
    model_turn_payload["tool_effect_protocol"] = serde_json::json!(1);
    let model_turn_fact = NewFact {
        kind: "model.turn".into(),
        key: "model:1:0".into(),
        payload: model_turn_payload,
    };

    // Case 1: Hard crash -> only user.message + model.turn + tool.prepared in log.
    log.append(
        &thread,
        &[
            NewFact {
                kind: "user.message".into(),
                key: "user:1".into(),
                payload: serde_json::json!({ "text": "run never_replay bash" }),
            },
            model_turn_fact.clone(),
            prepared_fact.clone(),
        ],
        None,
    )
    .expect("append orphan");

    let orphan_facts = log.read(&thread).expect("read orphan");
    assert_eq!(
        inspect_interrupted_turn_from_facts(&orphan_facts).unwrap(),
        InterruptedTurnState::UnresolvedTool
    );
    let obligations = inspect_unresolved_effect_obligations_from_facts(&orphan_facts);
    assert_eq!(obligations, vec![prepared_key.clone()]);

    // Explicit host reconciliation clears obligations while preserving tool.prepared.
    let report = append_effect_reconciled(
        &log,
        &writer,
        session_id,
        format!("sha256:{}", "f".repeat(64)),
        1_700_000_000_000,
    )
    .expect("reconcile");
    assert!(!report.already_clear);
    assert_eq!(report.reconciled_obligations, vec![prepared_key.clone()]);

    let after_reconcile = log.read(&thread).expect("read reconciled");
    assert!(inspect_unresolved_effect_obligations_from_facts(&after_reconcile).is_empty());
    assert!(
        after_reconcile
            .iter()
            .any(|fact| fact.kind == "tool.prepared"),
        "historical tool.prepared fact must remain immutable in audit log"
    );

    // Case 2: Graceful stdio EOF settles cancelled tool.result -> zero open obligations.
    let log2 = FileLog::open(temp.path().join("log2")).expect("open log2");
    let settled_result = ToolExecutionResultV1 {
        schema: TOOL_RESULT_SCHEMA.into(),
        identity: prepared.identity.clone(),
        prepared_digest: prepared.digest().expect("digest"),
        outcome: ToolExecutionOutcome::Cancelled,
        exit_code: Some(137),
        output: serde_json::Value::String(
            serde_json::json!({
                "kind": "aster.fact_tool_result.v1",
                "text": "[Command cancelled]",
                "is_error": true,
                "images": [],
                "exit_code": 137,
                "outcome": "cancelled",
                "observation_incomplete": false,
                "metadata": {
                    "exit_code": 137,
                    "command_cancelled": true,
                    "output_complete": false,
                }
            })
            .to_string(),
        ),
        effects: ToolEffectObservationV1::complete(Vec::new()),
    };
    let result_fact = NewFact {
        kind: "tool.result".into(),
        key: "tool-result:1:0:call-never-replay-1".into(),
        payload: serde_json::json!({
            "toolCallId": "call-never-replay-1",
            "ok": false,
            "output": "",
            "receipt": settled_result,
        }),
    };
    log2.append(
        &thread,
        &[
            NewFact {
                kind: "user.message".into(),
                key: "user:1".into(),
                payload: serde_json::json!({ "text": "run never_replay bash" }),
            },
            model_turn_fact,
            prepared_fact,
            result_fact,
        ],
        None,
    )
    .expect("append settled");

    let settled_facts = log2.read(&thread).expect("read settled");
    let settled_probe = aster_effect::inspect_coding_phase(&settled_facts).unwrap();
    let settled_obligations = inspect_unresolved_effect_obligations_from_facts(&settled_facts);
    assert!(
        settled_obligations.is_empty(),
        "cleanly cancelled never_replay tool must leave zero unresolved obligations: {settled_obligations:?}, probe={settled_probe:?}"
    );
    assert_ne!(
        inspect_interrupted_turn_from_facts(&settled_facts).unwrap(),
        InterruptedTurnState::UnresolvedTool,
        "probe={settled_probe:?}, obligations={settled_obligations:?}"
    );
}
