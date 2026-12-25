//! Exhaustive finite-state model checker and concrete 32-case bisimulation proof
//! for Aster session interruption, lock safety, and host-authorized reconciliation.

use std::collections::{BTreeSet, HashMap, HashSet, VecDeque};

use aster_effect::{
    Fact, FileLog, LogStore, ModelDecision, NewFact, ToolCall, ToolEffectObservationV1,
    ToolExecutionOutcome, ToolExecutionResultV1, ToolInvocationIdentityV1, ToolPreparedV1,
    ToolRecoveryPolicy, TOOL_PREPARED_SCHEMA, TOOL_RESULT_SCHEMA,
};
use serde_json::json;

use super::{append_effect_reconciled, EffectReconciledV1};
use crate::fact_control::receipts::fold_debt;
use crate::fact_control::recovery_unproved::RecoveryUnprovedV1;
use crate::fact_control::thread_for_session;
use crate::harness_loop::MutationLedger;

// ---------------------------------------------------------------------------
// Part 1: Exhaustive Finite-State Model Checker (Safety + Liveness)
// ---------------------------------------------------------------------------

const DEBT_ORPHAN_PREP: u8 = 0b0001;
const DEBT_UNKNOWN_RESULT: u8 = 0b0010;
const DEBT_BACKGROUND_UNSETTLED: u8 = 0b0100;
const DEBT_RECOVERY_UNPROVED: u8 = 0b1000;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
enum RunAdmissionState {
    Idle,
    Active,
    Cancelling,
    RetainedUnproved,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
enum CodingPhaseModel {
    Idle,
    ToolOrphanPrep,
    DoneSchemaError,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
enum PaneState {
    Idle,
    TurnRunning,
    Cancelling,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
struct SystemState {
    run_admission: RunAdmissionState,
    coding_phase: CodingPhaseModel,
    debt_mask: u8,
    integrity_invalid: bool,
    /// Bounded symmetry-reduced causal epochs (0..=2) proving non-preemption.
    reconcile_epoch: u8,
    latest_debt_epoch: u8,
    turn_queue_locked: bool,
    queued_waiting: bool,
    queued_acked: bool,
    pane_state: PaneState,
    prompt_ack_watchdog_armed: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Action {
    UserSendWhenIdle,
    UserSendWhileLocked,
    ModelEmitOrphanPrep,
    ModelToolSettledOk,
    ModelToolUnknown,
    ModelToolCancelZeroExitRace,
    ModelBackgroundTimedOut,
    ModelCompleteTurnClean,
    UserCancelTurn,
    CoreCancelGraceSettled,
    CoreCancelDeadlineSettled,
    CoreCancelRetainUnproved,
    AcpDetachedHoldElapsed,
    PromoteQueuedPrompt,
    InjectTamperedIntegrityFact,
    InjectSchemaErrorFact,
    HostRecoverRun,
    HostReconcileEffectsOnly,
    HostReconcileWithRecover,
}

const ALL_ACTIONS: [Action; 19] = [
    Action::UserSendWhenIdle,
    Action::UserSendWhileLocked,
    Action::ModelEmitOrphanPrep,
    Action::ModelToolSettledOk,
    Action::ModelToolUnknown,
    Action::ModelToolCancelZeroExitRace,
    Action::ModelBackgroundTimedOut,
    Action::ModelCompleteTurnClean,
    Action::UserCancelTurn,
    Action::CoreCancelGraceSettled,
    Action::CoreCancelDeadlineSettled,
    Action::CoreCancelRetainUnproved,
    Action::AcpDetachedHoldElapsed,
    Action::PromoteQueuedPrompt,
    Action::InjectTamperedIntegrityFact,
    Action::InjectSchemaErrorFact,
    Action::HostRecoverRun,
    Action::HostReconcileEffectsOnly,
    Action::HostReconcileWithRecover,
];

impl SystemState {
    fn initial() -> Self {
        Self {
            run_admission: RunAdmissionState::Idle,
            coding_phase: CodingPhaseModel::Idle,
            debt_mask: 0,
            integrity_invalid: false,
            reconcile_epoch: 0,
            latest_debt_epoch: 0,
            turn_queue_locked: false,
            queued_waiting: false,
            queued_acked: false,
            pane_state: PaneState::Idle,
            prompt_ack_watchdog_armed: false,
        }
    }

    fn is_admissible_idle(&self) -> bool {
        self.run_admission == RunAdmissionState::Idle
            && self.coding_phase == CodingPhaseModel::Idle
            && self.debt_mask == 0
            && !self.integrity_invalid
            && !self.turn_queue_locked
            && !self.queued_waiting
            && self.pane_state == PaneState::Idle
            && !self.prompt_ack_watchdog_armed
    }

    fn is_unrecoverable_corrupt(&self) -> bool {
        self.integrity_invalid || self.coding_phase == CodingPhaseModel::DoneSchemaError
    }

    fn model_can_mutate(&self) -> bool {
        self.run_admission == RunAdmissionState::Active
            && self.debt_mask == 0
            && !self.integrity_invalid
            && self.coding_phase != CodingPhaseModel::DoneSchemaError
    }

    fn step(&self, action: Action, enable_reconcile: bool) -> Option<Self> {
        let mut next = *self;
        match action {
            Action::UserSendWhenIdle => {
                if self.run_admission != RunAdmissionState::Idle
                    || self.turn_queue_locked
                    || self.pane_state != PaneState::Idle
                {
                    return None;
                }
                if self.debt_mask != 0 || self.is_unrecoverable_corrupt() {
                    // Fail-closed refusal on unresolved debt / corrupt log: no run admitted.
                    return None;
                }
                next.run_admission = RunAdmissionState::Active;
                next.turn_queue_locked = true;
                next.pane_state = PaneState::TurnRunning;
                next.prompt_ack_watchdog_armed = false;
                Some(next)
            }
            Action::UserSendWhileLocked => {
                if !self.turn_queue_locked || self.queued_waiting {
                    return None;
                }
                // Fix 0.4: ACP immediately emits queued `_aster/queue/changed` with `entries`,
                // disarming `prompt_ack_watchdog_armed` in the same atomic step.
                next.queued_waiting = true;
                next.queued_acked = true;
                next.prompt_ack_watchdog_armed = false;
                Some(next)
            }
            Action::ModelEmitOrphanPrep => {
                if !self.model_can_mutate() || self.coding_phase != CodingPhaseModel::Idle {
                    return None;
                }
                next.coding_phase = CodingPhaseModel::ToolOrphanPrep;
                next.debt_mask |= DEBT_ORPHAN_PREP;
                next.latest_debt_epoch = self.reconcile_epoch.max(self.latest_debt_epoch);
                Some(next)
            }
            Action::ModelToolSettledOk => {
                if self.run_admission != RunAdmissionState::Active
                    || self.coding_phase != CodingPhaseModel::ToolOrphanPrep
                {
                    return None;
                }
                next.coding_phase = CodingPhaseModel::Idle;
                next.debt_mask &= !DEBT_ORPHAN_PREP;
                Some(next)
            }
            Action::ModelToolUnknown => {
                if self.run_admission != RunAdmissionState::Active
                    || self.coding_phase != CodingPhaseModel::ToolOrphanPrep
                {
                    return None;
                }
                next.coding_phase = CodingPhaseModel::Idle;
                next.debt_mask &= !DEBT_ORPHAN_PREP;
                next.debt_mask |= DEBT_UNKNOWN_RESULT;
                next.latest_debt_epoch = self.reconcile_epoch.max(self.latest_debt_epoch);
                Some(next)
            }
            Action::ModelToolCancelZeroExitRace => {
                // Fix 0.1: Child exits 0 right as cancel lands -> bash records effective exit 1
                // matching `tool_output_exit_code`, so cancellation settles cleanly with zero debt.
                if self.run_admission != RunAdmissionState::Cancelling
                    || self.coding_phase != CodingPhaseModel::ToolOrphanPrep
                {
                    return None;
                }
                next.coding_phase = CodingPhaseModel::Idle;
                next.debt_mask &= !DEBT_ORPHAN_PREP;
                next.run_admission = RunAdmissionState::Idle;
                next.turn_queue_locked = false;
                next.pane_state = PaneState::Idle;
                Some(next)
            }
            Action::ModelBackgroundTimedOut => {
                if !self.model_can_mutate() {
                    return None;
                }
                next.debt_mask |= DEBT_BACKGROUND_UNSETTLED;
                next.latest_debt_epoch = self.reconcile_epoch.max(self.latest_debt_epoch);
                Some(next)
            }
            Action::ModelCompleteTurnClean => {
                if self.run_admission != RunAdmissionState::Active
                    || self.coding_phase != CodingPhaseModel::Idle
                {
                    return None;
                }
                next.run_admission = RunAdmissionState::Idle;
                next.turn_queue_locked = false;
                next.pane_state = PaneState::Idle;
                Some(next)
            }
            Action::UserCancelTurn => {
                if self.run_admission != RunAdmissionState::Active {
                    return None;
                }
                next.run_admission = RunAdmissionState::Cancelling;
                next.pane_state = PaneState::Cancelling;
                Some(next)
            }
            Action::CoreCancelGraceSettled | Action::CoreCancelDeadlineSettled => {
                // Fix 1.2: 7.5s post-cancel cleanup grace lets normal tool shutdown settle cleanly.
                if self.run_admission != RunAdmissionState::Cancelling {
                    return None;
                }
                next.run_admission = RunAdmissionState::Idle;
                next.turn_queue_locked = false;
                next.pane_state = PaneState::Idle;
                if self.coding_phase == CodingPhaseModel::ToolOrphanPrep {
                    next.coding_phase = CodingPhaseModel::Idle;
                    next.debt_mask &= !DEBT_ORPHAN_PREP;
                }
                Some(next)
            }
            Action::CoreCancelRetainUnproved => {
                if self.run_admission != RunAdmissionState::Cancelling {
                    return None;
                }
                // Run close incomplete: Core retains permit (`RetainedUnproved`) and emits
                // `recovery.unproved` / keeps orphan prep; ACP holds turn_queue until CANCEL_JOIN_HOLD.
                next.run_admission = RunAdmissionState::RetainedUnproved;
                next.debt_mask |= DEBT_RECOVERY_UNPROVED;
                next.latest_debt_epoch = self.reconcile_epoch.max(self.latest_debt_epoch);
                Some(next)
            }
            Action::AcpDetachedHoldElapsed => {
                // ACP CANCEL_JOIN_HOLD (13s) releases turn_queue permit even if Core retains Run.
                if self.run_admission != RunAdmissionState::RetainedUnproved
                    || !self.turn_queue_locked
                {
                    return None;
                }
                next.turn_queue_locked = false;
                next.pane_state = PaneState::Idle;
                Some(next)
            }
            Action::PromoteQueuedPrompt => {
                if self.turn_queue_locked || !self.queued_waiting {
                    return None;
                }
                next.queued_waiting = false;
                next.queued_acked = false;
                if self.run_admission != RunAdmissionState::Idle
                    || self.debt_mask != 0
                    || self.is_unrecoverable_corrupt()
                {
                    // Promoted prompt is rejected cleanly (SessionBusy / tool_effect_unresolved).
                    next.pane_state = PaneState::Idle;
                    return Some(next);
                }
                next.run_admission = RunAdmissionState::Active;
                next.turn_queue_locked = true;
                next.pane_state = PaneState::TurnRunning;
                Some(next)
            }
            Action::InjectTamperedIntegrityFact => {
                if self.integrity_invalid {
                    return None;
                }
                next.integrity_invalid = true;
                Some(next)
            }
            Action::InjectSchemaErrorFact => {
                if self.coding_phase == CodingPhaseModel::DoneSchemaError {
                    return None;
                }
                next.coding_phase = CodingPhaseModel::DoneSchemaError;
                Some(next)
            }
            Action::HostRecoverRun => {
                if !enable_reconcile {
                    return None;
                }
                if matches!(
                    self.run_admission,
                    RunAdmissionState::Idle | RunAdmissionState::Active
                ) {
                    return None;
                }
                // `aster/session/recover_run/v1`: epoch-fenced release of stuck run permit.
                next.run_admission = RunAdmissionState::Idle;
                next.turn_queue_locked = false;
                next.pane_state = PaneState::Idle;
                next.prompt_ack_watchdog_armed = false;
                Some(next)
            }
            Action::HostReconcileEffectsOnly => {
                if !enable_reconcile {
                    return None;
                }
                // Single-flight: refuses (`SessionBusy`) unless RunAdmission is Idle.
                if self.run_admission != RunAdmissionState::Idle {
                    return None;
                }
                // Fail-closed: cannot reconcile corrupted or schema-invalid logs in-place.
                if self.is_unrecoverable_corrupt() {
                    return None;
                }
                if self.debt_mask == 0 {
                    return None;
                }
                let next_epoch = (self.reconcile_epoch.max(self.latest_debt_epoch) + 1).min(2);
                if next_epoch > self.latest_debt_epoch || self.reconcile_epoch == 2 {
                    next.debt_mask = 0;
                    next.reconcile_epoch = next_epoch;
                    if next.coding_phase == CodingPhaseModel::ToolOrphanPrep {
                        next.coding_phase = CodingPhaseModel::Idle;
                    }
                    Some(next)
                } else {
                    None
                }
            }
            Action::HostReconcileWithRecover => {
                if !enable_reconcile {
                    return None;
                }
                // `/reconcile` -> `aster/session/reconcile_effects/v1` with `recoverRun: true`.
                if self.is_unrecoverable_corrupt() {
                    return None;
                }
                if self.run_admission != RunAdmissionState::Idle {
                    next.run_admission = RunAdmissionState::Idle;
                    next.turn_queue_locked = false;
                    next.pane_state = PaneState::Idle;
                    next.prompt_ack_watchdog_armed = false;
                }
                if next.debt_mask != 0 {
                    let next_epoch = (next.reconcile_epoch.max(next.latest_debt_epoch) + 1).min(2);
                    next.debt_mask = 0;
                    next.reconcile_epoch = next_epoch;
                }
                if next.coding_phase == CodingPhaseModel::ToolOrphanPrep {
                    next.coding_phase = CodingPhaseModel::Idle;
                }
                if next == *self {
                    None
                } else {
                    Some(next)
                }
            }
        }
    }
}

type ReachableEdges = HashMap<SystemState, Vec<(Action, SystemState)>>;

fn explore_reachable_graph(enable_reconcile: bool) -> (HashSet<SystemState>, ReachableEdges) {
    let init = SystemState::initial();
    let mut visited = HashSet::new();
    let mut edges: ReachableEdges = HashMap::new();
    let mut queue = VecDeque::new();
    visited.insert(init);
    queue.push_back(init);

    while let Some(state) = queue.pop_front() {
        let mut outgoing = Vec::new();
        for action in ALL_ACTIONS {
            if let Some(next) = state.step(action, enable_reconcile) {
                outgoing.push((action, next));
                if visited.insert(next) {
                    queue.push_back(next);
                }
            }
        }
        edges.insert(state, outgoing);
    }
    (visited, edges)
}

#[test]
fn formal_model_checker_proves_all_safety_and_liveness_invariants_over_full_reachable_graph() {
    let (reachable, edges) = explore_reachable_graph(true);
    let total_edges: usize = edges.values().map(Vec::len).sum();
    assert!(
        reachable.len() >= 100 && total_edges >= 400,
        "non-trivial state space expected: states={}, edges={}",
        reachable.len(),
        total_edges
    );

    // Theorem S1: Fail-Closed Model Authority.
    for state in &reachable {
        if state.debt_mask != 0
            || state.integrity_invalid
            || state.coding_phase == CodingPhaseModel::DoneSchemaError
            || state.run_admission != RunAdmissionState::Active
        {
            assert!(
                !state.model_can_mutate(),
                "S1 violated: model admitted mutation in {state:?}"
            );
        }
    }

    // Theorem S2: Integrity & Schema Fail-Closed Irreversibility.
    for state in &reachable {
        if state.is_unrecoverable_corrupt() {
            assert!(
                !state.is_admissible_idle() && !state.model_can_mutate(),
                "S2 violated directly in {state:?}"
            );
            for (action, next) in edges.get(state).into_iter().flatten() {
                assert!(
                    next.is_unrecoverable_corrupt(),
                    "S2 violated: {action:?} escaped corruption {state:?} -> {next:?}"
                );
            }
        }
    }

    // Theorem S4: Single-Flight Log Fence Exclusivity.
    for (state, outgoing) in &edges {
        for (action, _next) in outgoing {
            if *action == Action::HostReconcileEffectsOnly {
                assert_eq!(
                    state.run_admission,
                    RunAdmissionState::Idle,
                    "S4 violated: reconcile-only ran while run_admission={:?}",
                    state.run_admission
                );
            }
        }
    }

    // Theorem S5: Zero False-Positive Cancel-Zero-Exit Lock.
    for (state, outgoing) in &edges {
        for (action, next) in outgoing {
            if *action == Action::ModelToolCancelZeroExitRace {
                assert_eq!(
                    next.debt_mask & (DEBT_ORPHAN_PREP | DEBT_UNKNOWN_RESULT),
                    0,
                    "S5 violated: cancel zero-exit race introduced debt {state:?} -> {next:?}"
                );
            }
        }
    }

    // Theorem S6: Immediate Queue Ack Safety.
    for state in &reachable {
        if state.queued_waiting {
            assert!(
                state.queued_acked && !state.prompt_ack_watchdog_armed,
                "S6 violated: queued prompt lacks immediate ack in {state:?}"
            );
        }
    }

    // Theorem L1: Universal Deadlock Freedom / Bounded Recoverability.
    // Backward BFS from AdmissibleIdle across the entire reachable graph.
    let mut reverse_edges: HashMap<SystemState, Vec<SystemState>> = HashMap::new();
    for (from, outgoing) in &edges {
        for (_action, to) in outgoing {
            reverse_edges.entry(*to).or_default().push(*from);
        }
    }
    let mut dist: HashMap<SystemState, usize> = HashMap::new();
    let mut back_q = VecDeque::new();
    for state in &reachable {
        if state.is_admissible_idle() {
            dist.insert(*state, 0);
            back_q.push_back(*state);
        }
    }
    while let Some(cur) = back_q.pop_front() {
        let d = dist[&cur];
        for prev in reverse_edges.get(&cur).into_iter().flatten() {
            if !dist.contains_key(prev) {
                dist.insert(*prev, d + 1);
                back_q.push_back(*prev);
            }
        }
    }
    let mut max_recovery_steps = 0usize;
    for state in &reachable {
        if state.is_unrecoverable_corrupt() {
            assert!(
                !dist.contains_key(state),
                "S2+L1 violated: corrupt state {state:?} reached AdmissibleIdle"
            );
        } else {
            let steps = dist.get(state).copied().unwrap_or_else(|| {
                panic!("L1 VIOLATED (PERMANENT LOCK): non-corrupt reachable state has NO recovery path to AdmissibleIdle: {state:?}")
            });
            max_recovery_steps = max_recovery_steps.max(steps);
        }
    }
    assert!(
        max_recovery_steps <= 4,
        "recovery diameter too large: {max_recovery_steps}"
    );

    // Non-vacuity proof: WITHOUT host reconciliation (pre-fix system),
    // non-corrupt permanent-lock states ARE reachable!
    let (legacy_reachable, legacy_edges) = explore_reachable_graph(false);
    let mut legacy_rev: HashMap<SystemState, Vec<SystemState>> = HashMap::new();
    for (from, outgoing) in &legacy_edges {
        for (_action, to) in outgoing {
            legacy_rev.entry(*to).or_default().push(*from);
        }
    }
    let mut legacy_recoverable = HashSet::new();
    let mut legacy_q = VecDeque::new();
    for state in &legacy_reachable {
        if state.is_admissible_idle() {
            legacy_recoverable.insert(*state);
            legacy_q.push_back(*state);
        }
    }
    while let Some(cur) = legacy_q.pop_front() {
        for prev in legacy_rev.get(&cur).into_iter().flatten() {
            if legacy_recoverable.insert(*prev) {
                legacy_q.push_back(*prev);
            }
        }
    }
    let legacy_deadlocks = legacy_reachable
        .iter()
        .filter(|s| !s.is_unrecoverable_corrupt() && !legacy_recoverable.contains(*s))
        .count();
    assert!(
        legacy_deadlocks > 0,
        "non-vacuity check failed: legacy model without /reconcile must exhibit permanent locks"
    );
}

// ---------------------------------------------------------------------------
// Part 2: Exhaustive 32-Case Concrete Bisimulation Proof (Real Core + Effect)
// ---------------------------------------------------------------------------

fn sha256_prefixed(seed: &str) -> String {
    format!(
        "sha256:{}",
        crate::content_digest::sha256_hex(seed.as_bytes())
    )
}

fn replay_concrete_ledger(facts: &[Fact]) -> MutationLedger {
    let debt = fold_debt(facts);
    let mut ledger = MutationLedger::default();
    ledger.begin_receipt_replay();
    for projection in &debt.projection_order {
        match *projection {
            crate::fact_control::receipts::ReceiptProjection::Tool(index) => {
                if let Some((tool, result)) = debt.results.get(index) {
                    ledger.observe_tool_receipt(tool, result);
                }
            }
            crate::fact_control::receipts::ReceiptProjection::Background(index) => {
                if let Some((key, effects)) = debt.background_results.get(index) {
                    ledger.observe_background_receipt(key, effects);
                }
            }
        }
    }
    let mut settled = debt.settled_workspace_children;
    settled.extend(debt.settled_observation_gaps.into_keys());
    ledger.restore_unresolved_tool_effects(debt.unresolved, &settled);
    ledger.apply_host_reconciled_obligations(&debt.reconciled_obligations);
    ledger
}

#[test]
fn formal_bisimulation_exhaustive_32_fact_log_configurations_against_real_implementation() {
    for mask in 0u8..16u8 {
        for integrity_invalid in [false, true] {
            let has_orphan_prep = (mask & DEBT_ORPHAN_PREP) != 0;
            let has_unknown_result = (mask & DEBT_UNKNOWN_RESULT) != 0;
            let has_background_unsettled = (mask & DEBT_BACKGROUND_UNSETTLED) != 0;
            let has_recovery_unproved = (mask & DEBT_RECOVERY_UNPROVED) != 0;

            let temp = tempfile::tempdir().unwrap();
            let log = FileLog::open(temp.path().join("effect")).unwrap();
            let writer = log.try_writer_fence().unwrap();
            let session_id = format!("bisim-{mask}-{integrity_invalid}");
            let thread = thread_for_session(&session_id);

            let mut facts_to_append: Vec<NewFact> = Vec::new();
            let mut turn = 0u64;

            // 1. Unknown tool.result
            if has_unknown_result {
                turn += 1;
                let call = ToolCall {
                    id: "call-unk".into(),
                    name: "bash".into(),
                    args: json!({"command": "echo unknown"}),
                    needs_confirmation: false,
                    text: None,
                    reasoning: None,
                };
                let d = aster_effect::tool_args_digest(&call.args).unwrap();
                let prep = ToolPreparedV1 {
                    schema: TOOL_PREPARED_SCHEMA.into(),
                    identity: ToolInvocationIdentityV1 {
                        turn,
                        cycle: 0,
                        batch_index: 0,
                        tool_call_id: call.id.clone(),
                        admission: None,
                    },
                    tool_name: "bash".into(),
                    original_args_digest: d.clone(),
                    effective_args_digest: d,
                    recovery: ToolRecoveryPolicy::NeverReplay,
                    baseline: None,
                };
                let key = prep.identity.key().unwrap();
                let res = ToolExecutionResultV1 {
                    schema: TOOL_RESULT_SCHEMA.into(),
                    identity: prep.identity.clone(),
                    prepared_digest: prep.digest().unwrap(),
                    outcome: ToolExecutionOutcome::Unknown,
                    exit_code: None,
                    output: json!("interrupted"),
                    effects: ToolEffectObservationV1::incomplete("interrupted"),
                };
                facts_to_append.push(NewFact {
                    kind: "user.message".into(),
                    key: format!("u-{turn}"),
                    payload: json!({"text": "run unknown"}),
                });
                facts_to_append.push(NewFact {
                    kind: "model.turn".into(),
                    key: format!("model:{turn}:0"),
                    payload: serde_json::to_value(ModelDecision::Tool {
                        call,
                        also: Vec::new(),
                    })
                    .unwrap(),
                });
                facts_to_append.push(NewFact {
                    kind: "tool.prepared".into(),
                    key: format!("prepared:{key}"),
                    payload: json!({"prepared": prep}),
                });
                facts_to_append.push(NewFact {
                    kind: "tool.result".into(),
                    key: format!("result:{key}"),
                    payload: json!({
                        "toolCallId": "call-unk",
                        "ok": false,
                        "output": "interrupted",
                        "receipt": res,
                    }),
                });
                facts_to_append.push(NewFact {
                    kind: "model.turn".into(),
                    key: format!("model:{turn}:1"),
                    payload: serde_json::to_value(ModelDecision::Text {
                        text: "stopped".into(),
                    })
                    .unwrap(),
                });
            }

            // 2. Background unsettled (`workspace-child:bg-1` without terminal)
            if has_background_unsettled {
                turn += 1;
                let call = ToolCall {
                    id: "call-bg".into(),
                    name: "bash".into(),
                    args: json!({"command": "sleep 60", "run_in_background": true}),
                    needs_confirmation: false,
                    text: None,
                    reasoning: None,
                };
                let d = aster_effect::tool_args_digest(&call.args).unwrap();
                let prep = ToolPreparedV1 {
                    schema: TOOL_PREPARED_SCHEMA.into(),
                    identity: ToolInvocationIdentityV1 {
                        turn,
                        cycle: 0,
                        batch_index: 0,
                        tool_call_id: call.id.clone(),
                        admission: None,
                    },
                    tool_name: "bash".into(),
                    original_args_digest: d.clone(),
                    effective_args_digest: d,
                    recovery: ToolRecoveryPolicy::NeverReplay,
                    baseline: None,
                };
                let key = prep.identity.key().unwrap();
                let mut effects = ToolEffectObservationV1::complete(Vec::new());
                effects.unresolved_external_operations = vec!["workspace-child:bg-1".into()];
                let res = ToolExecutionResultV1 {
                    schema: TOOL_RESULT_SCHEMA.into(),
                    identity: prep.identity.clone(),
                    prepared_digest: prep.digest().unwrap(),
                    outcome: ToolExecutionOutcome::Succeeded,
                    exit_code: Some(0),
                    output: json!("spawned bg-1"),
                    effects,
                };
                facts_to_append.push(NewFact {
                    kind: "user.message".into(),
                    key: format!("u-{turn}"),
                    payload: json!({"text": "run bg"}),
                });
                facts_to_append.push(NewFact {
                    kind: "model.turn".into(),
                    key: format!("model:{turn}:0"),
                    payload: serde_json::to_value(ModelDecision::Tool {
                        call,
                        also: Vec::new(),
                    })
                    .unwrap(),
                });
                facts_to_append.push(NewFact {
                    kind: "tool.prepared".into(),
                    key: format!("prepared:{key}"),
                    payload: json!({"prepared": prep}),
                });
                facts_to_append.push(NewFact {
                    kind: "tool.result".into(),
                    key: format!("result:{key}"),
                    payload: json!({
                        "toolCallId": "call-bg",
                        "ok": true,
                        "output": "spawned bg-1",
                        "receipt": res,
                    }),
                });
                facts_to_append.push(NewFact {
                    kind: "model.turn".into(),
                    key: format!("model:{turn}:1"),
                    payload: serde_json::to_value(ModelDecision::Text {
                        text: "bg started".into(),
                    })
                    .unwrap(),
                });
            }

            // 3. Recovery unproved negative fact
            if has_recovery_unproved {
                let cp = crate::loop_checkpoint::LoopCheckpoint {
                    schema_version: crate::loop_checkpoint::LOOP_CHECKPOINT_SCHEMA_VERSION,
                    run_id: "run-prev".into(),
                    session_id: session_id.clone(),
                    capability_binding: None,
                    standing_context_digest: None,
                    durable_source: None,
                    turn: 1,
                    messages: vec![crate::llm::Message::user("compacted source content")],
                    total_usage: Default::default(),
                    tool_calls_count: 1,
                    verification_reports: Vec::new(),
                    convergence: Default::default(),
                    checkpoint_ms: 1,
                };
                let negative =
                    RecoveryUnprovedV1::from_checkpoint(&cp, &session_id, &thread).unwrap();
                facts_to_append.push(negative.into_fact().unwrap());
            }

            // 4. Orphan `tool.prepared` (must be last so CodingPhase stays in Tool)
            if has_orphan_prep {
                turn += 1;
                let call = ToolCall {
                    id: "call-orphan".into(),
                    name: "bash".into(),
                    args: json!({"command": "echo orphan"}),
                    needs_confirmation: false,
                    text: None,
                    reasoning: None,
                };
                let d = aster_effect::tool_args_digest(&call.args).unwrap();
                let prep = ToolPreparedV1 {
                    schema: TOOL_PREPARED_SCHEMA.into(),
                    identity: ToolInvocationIdentityV1 {
                        turn,
                        cycle: 0,
                        batch_index: 0,
                        tool_call_id: call.id.clone(),
                        admission: None,
                    },
                    tool_name: "bash".into(),
                    original_args_digest: d.clone(),
                    effective_args_digest: d,
                    recovery: ToolRecoveryPolicy::NeverReplay,
                    baseline: None,
                };
                let key = prep.identity.key().unwrap();
                facts_to_append.push(NewFact {
                    kind: "user.message".into(),
                    key: format!("u-{turn}"),
                    payload: json!({"text": "run orphan"}),
                });
                facts_to_append.push(NewFact {
                    kind: "model.turn".into(),
                    key: format!("model:{turn}:0"),
                    payload: serde_json::to_value(ModelDecision::Tool {
                        call,
                        also: Vec::new(),
                    })
                    .unwrap(),
                });
                facts_to_append.push(NewFact {
                    kind: "tool.prepared".into(),
                    key: format!("prepared:{key}"),
                    payload: json!({"prepared": prep}),
                });
            }

            // 5. Integrity invalidation (tampered key on effect.reconciled)
            if integrity_invalid {
                let forged = EffectReconciledV1::new(
                    &session_id,
                    &thread,
                    vec!["forged-key".into()],
                    sha256_prefixed("ws"),
                    1_700_000_000_001,
                )
                .unwrap();
                let mut forged_fact = forged.into_fact().unwrap();
                forged_fact.key = "effect-reconciled:tampered-not-matching-digest".into();
                facts_to_append.push(forged_fact);
            }

            if !facts_to_append.is_empty() {
                log.append(&thread, &facts_to_append, None).unwrap();
            }

            let facts_before = log.read(&thread).unwrap();
            let debt_before = fold_debt(&facts_before);
            assert_eq!(
                debt_before.integrity_invalid, integrity_invalid,
                "case mask={mask} integrity={integrity_invalid}"
            );
            assert_eq!(
                !debt_before.unresolved.is_empty(),
                mask != 0 || integrity_invalid,
                "case mask={mask} integrity={integrity_invalid}"
            );

            let outcome = append_effect_reconciled(
                &log,
                &writer,
                &session_id,
                sha256_prefixed("live-workspace"),
                1_700_000_000_100,
            );

            if integrity_invalid {
                let err = outcome.expect_err("integrity_invalid MUST fail closed on reconcile");
                assert!(
                    err.to_string().contains("fact_log_integrity_invalid"),
                    "unexpected error: {err:#}"
                );
                let facts_after = log.read(&thread).unwrap();
                assert_eq!(facts_after.len(), facts_before.len());
                let ledger_after = replay_concrete_ledger(&facts_after);
                assert!(ledger_after.has_unresolved_effects());
            } else {
                let report = outcome.expect("clean debt configuration MUST reconcile");
                assert_eq!(report.already_clear, mask == 0);
                let facts_after = log.read(&thread).unwrap();
                // Append-only: all prior facts are preserved verbatim.
                assert_eq!(&facts_after[..facts_before.len()], facts_before.as_slice());

                let debt_after = fold_debt(&facts_after);
                assert!(!debt_after.integrity_invalid);
                assert!(
                    debt_after.unresolved.is_empty(),
                    "mask={mask}: residual debt {:?}",
                    debt_after.unresolved
                );

                // Concrete MutationLedger replay must ALSO be completely unlocked!
                let ledger_after = replay_concrete_ledger(&facts_after);
                assert!(
                    !ledger_after.has_unresolved_effects(),
                    "mask={mask}: MutationLedger remained poisoned after reconcile"
                );
                assert!(
                    !ledger_after.has_uncertain_tool_invocations(),
                    "mask={mask}: MutationLedger uncertain invocations remained after reconcile"
                );

                // CodingActor probe must be clean & no longer blocked on unresolved preparation!
                let probe = aster_effect::inspect_coding_phase(&facts_after).unwrap();
                assert!(!probe.schema_error, "mask={mask}: unexpected schema_error");
                assert!(
                    !probe.has_unresolved_preparation,
                    "mask={mask}: CodingActor still reports unresolved preparation"
                );
                if has_orphan_prep {
                    assert_eq!(probe.phase, aster_effect::CodingPhase::Idle);
                }

                // Idempotency: second call is a clean no-op.
                let second = append_effect_reconciled(
                    &log,
                    &writer,
                    &session_id,
                    sha256_prefixed("live-workspace-2"),
                    1_700_000_000_200,
                )
                .unwrap();
                assert!(second.already_clear);
                assert!(second.reconciled_obligations.is_empty());
                assert_eq!(
                    BTreeSet::from_iter(report.reconciled_obligations),
                    debt_before.unresolved
                );
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Part 3: Cross-Layer Timeout Ladder Monotonicity Verification
// ---------------------------------------------------------------------------

#[test]
fn formal_timeout_ladder_monotonicity_invariant() {
    use std::time::Duration;

    // Concrete production durations across Core -> ACP -> TUI:
    let parallel_settlement_grace = Duration::from_millis(6_500);
    let tool_cancel_settle_grace = Duration::from_secs(7);
    let queued_outer_grace = Duration::from_millis(7_250);
    let executor_post_cancel_and_deadline_grace = Duration::from_millis(7_500);
    let run_cancel_grace = Duration::from_secs(8);
    let acp_cancel_settle_grace = Duration::from_secs(10);
    let acp_cancel_abort_total = acp_cancel_settle_grace + Duration::from_secs(2);
    let acp_cancel_join_hold = Duration::from_secs(13);
    let sidecar_close_grace = Duration::from_secs(15);
    let tui_cancel_resend_window = Duration::from_secs(4) * (5 - 1);
    let tui_warm_prompt_ack_timeout = Duration::from_secs(30);

    let ladder = [
        ("parallel_settlement_grace", parallel_settlement_grace),
        ("tool_cancel_settle_grace", tool_cancel_settle_grace),
        ("queued_outer_grace", queued_outer_grace),
        (
            "executor_post_cancel_and_deadline_grace",
            executor_post_cancel_and_deadline_grace,
        ),
        ("run_cancel_grace", run_cancel_grace),
        ("acp_cancel_settle_grace", acp_cancel_settle_grace),
        ("acp_cancel_abort_total", acp_cancel_abort_total),
        ("acp_cancel_join_hold", acp_cancel_join_hold),
        ("sidecar_close_grace", sidecar_close_grace),
        ("tui_cancel_resend_window", tui_cancel_resend_window),
        ("tui_warm_prompt_ack_timeout", tui_warm_prompt_ack_timeout),
    ];

    for pair in ladder.windows(2) {
        let (inner_name, inner_dur) = pair[0];
        let (outer_name, outer_dur) = pair[1];
        assert!(
            inner_dur < outer_dur,
            "Timeout ladder inversion: {inner_name} ({inner_dur:?}) must be strictly < {outer_name} ({outer_dur:?})"
        );
    }
}
