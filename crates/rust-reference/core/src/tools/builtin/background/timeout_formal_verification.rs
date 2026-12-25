//! Exhaustive state-space formal verification of `BackgroundTimeoutSettlement.tla` (#374).
//!
//! Performs full BFS over the finite transition system and cross-checks every
//! settled state directly against production `receipts::background_terminal_settled`.

use super::{
    BackgroundDisposition, ProcessSettlementBasis, BG_EXECUTION_TIMEOUT_MS,
    BG_MAX_EXECUTION_TIMEOUT_MS, BG_MIN_EXECUTION_TIMEOUT_MS, BG_SANDBOX_TIMEOUT_HEADROOM_MS,
};
use std::collections::{HashSet, VecDeque};

const MAX_DEADLINE_UNITS: u8 = 3;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum Phase {
    Idle,
    Running,
    Terminating,
    Observed,
    Settled,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum Trigger {
    None,
    Completed,
    Cancelled,
    OuterTimeout,
    InnerTimeout,
    AdmissionRefused,
    Failed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
struct ModelState {
    phase: Phase,
    deadline: u8,
    trigger: Trigger,
    obs_incomplete: bool,
    output_retained: bool,
    disposition: Option<BackgroundDisposition>,
    basis: Option<ProcessSettlementBasis>,
    process_settled: bool,
    output_complete: bool,
    has_exit_code: bool,
    debt_open: bool,
}

impl ModelState {
    fn init() -> Self {
        Self {
            phase: Phase::Idle,
            deadline: 1,
            trigger: Trigger::None,
            obs_incomplete: false,
            output_retained: true,
            disposition: None,
            basis: None,
            process_settled: false,
            output_complete: false,
            has_exit_code: false,
            debt_open: false,
        }
    }

    fn terminal_payload(&self) -> serde_json::Value {
        let timed_out = matches!(self.trigger, Trigger::OuterTimeout | Trigger::InnerTimeout);
        let cancelled = self.trigger == Trigger::Cancelled;
        serde_json::json!({
            "event": "exited",
            "disposition": self.disposition.map(BackgroundDisposition::as_str),
            "process_settlement_basis": self.basis.map(ProcessSettlementBasis::as_str),
            "process_settled": self.process_settled,
            "execution_future_released": true,
            "output_facts_retained": self.output_retained,
            "observation_incomplete": self.obs_incomplete,
            "timed_out": timed_out,
            "cancelled": cancelled,
            "output_complete": self.output_complete,
            "exit_code": if self.has_exit_code { serde_json::json!(0) } else { serde_json::Value::Null },
        })
    }

    fn check_invariants(&self) {
        // 1. DeadlineBounded
        assert!(
            (1..=MAX_DEADLINE_UNITS).contains(&self.deadline),
            "deadline out of bounds: {self:?}"
        );

        if self.phase != Phase::Settled {
            return;
        }

        // Cross-check production `background_terminal_settled` matches model `debt_open`.
        let payload = self.terminal_payload();
        let prod_settled = crate::fact_control::background_terminal_settled(&payload);
        assert_eq!(
            prod_settled, !self.debt_open,
            "production background_terminal_settled diverged from TLA+ model: state={self:?} payload={payload}"
        );

        // 2. IncompleteObservationFailsClosed (for all drop-contract/non-returned terminals)
        if self.obs_incomplete && self.trigger != Trigger::Completed {
            assert!(
                !self.process_settled && self.debt_open && !prod_settled,
                "incomplete observation must fail closed on non-completed terminal: {self:?}"
            );
        }

        // 3. LostOutputFactsFailClosed
        if !self.output_retained {
            assert_eq!(self.disposition, Some(BackgroundDisposition::Unknown));
            assert_eq!(self.basis, Some(ProcessSettlementBasis::Unproven));
            assert!(
                !self.process_settled && self.debt_open && !prod_settled,
                "lost output facts must fail closed: {self:?}"
            );
        }

        // 4. InnerSandboxTimeoutFailsClosed
        if self.trigger == Trigger::InnerTimeout {
            assert_eq!(self.basis, Some(ProcessSettlementBasis::Unproven));
            assert!(
                !self.process_settled && self.debt_open && !prod_settled,
                "inner sandbox timeout without outer drop must remain unproven: {self:?}"
            );
        }

        // 5. CleanOuterTimeoutSettlesWithoutDebt
        if self.trigger == Trigger::OuterTimeout && !self.obs_incomplete && self.output_retained {
            assert_eq!(self.disposition, Some(BackgroundDisposition::TimedOut));
            assert_eq!(
                self.basis,
                Some(ProcessSettlementBasis::BackendDropContract)
            );
            assert!(
                self.process_settled
                    && !self.output_complete
                    && !self.has_exit_code
                    && !self.debt_open
                    && prod_settled,
                "clean outer timeout under BackendDropContract must settle without debt: {self:?}"
            );
        }
    }

    fn successors(&self) -> Vec<Self> {
        let mut next = Vec::new();
        match self.phase {
            Phase::Idle => {
                for initial in 1..=MAX_DEADLINE_UNITS {
                    next.push(Self {
                        phase: Phase::Running,
                        deadline: initial,
                        trigger: Trigger::None,
                        obs_incomplete: false,
                        output_retained: true,
                        disposition: None,
                        basis: None,
                        process_settled: false,
                        output_complete: false,
                        has_exit_code: false,
                        debt_open: true,
                    });
                }
            }
            Phase::Running => {
                for delta in 1..=MAX_DEADLINE_UNITS {
                    let mut extended = *self;
                    extended.deadline = self.deadline.saturating_add(delta).min(MAX_DEADLINE_UNITS);
                    next.push(extended);
                }
                for trigger in [
                    Trigger::Completed,
                    Trigger::Cancelled,
                    Trigger::OuterTimeout,
                    Trigger::InnerTimeout,
                    Trigger::AdmissionRefused,
                    Trigger::Failed,
                ] {
                    let mut terminating = *self;
                    terminating.phase = Phase::Terminating;
                    terminating.trigger = trigger;
                    next.push(terminating);
                }
            }
            Phase::Terminating => {
                for obs_incomplete in [false, true] {
                    let mut observed = *self;
                    observed.phase = Phase::Observed;
                    observed.obs_incomplete = obs_incomplete;
                    next.push(observed);
                }
            }
            Phase::Observed => {
                for output_retained in [false, true] {
                    let disposition = if !output_retained {
                        BackgroundDisposition::Unknown
                    } else {
                        match self.trigger {
                            Trigger::Completed => BackgroundDisposition::Completed,
                            Trigger::Cancelled => {
                                if self.obs_incomplete {
                                    BackgroundDisposition::Unknown
                                } else {
                                    BackgroundDisposition::Cancelled
                                }
                            }
                            Trigger::OuterTimeout => {
                                if self.obs_incomplete {
                                    BackgroundDisposition::Unknown
                                } else {
                                    BackgroundDisposition::TimedOut
                                }
                            }
                            Trigger::InnerTimeout => BackgroundDisposition::TimedOut,
                            Trigger::AdmissionRefused | Trigger::Failed => {
                                BackgroundDisposition::Failed
                            }
                            Trigger::None => BackgroundDisposition::Unknown,
                        }
                    };
                    let basis = if !output_retained {
                        ProcessSettlementBasis::Unproven
                    } else if self.trigger == Trigger::AdmissionRefused && !self.obs_incomplete {
                        ProcessSettlementBasis::AdmissionRefused
                    } else {
                        match disposition {
                            BackgroundDisposition::Completed | BackgroundDisposition::Signalled => {
                                ProcessSettlementBasis::ExecutionReturned
                            }
                            BackgroundDisposition::Cancelled => {
                                ProcessSettlementBasis::BackendDropContract
                            }
                            BackgroundDisposition::TimedOut
                                if self.trigger == Trigger::OuterTimeout
                                    && !self.obs_incomplete =>
                            {
                                ProcessSettlementBasis::BackendDropContract
                            }
                            BackgroundDisposition::Failed
                            | BackgroundDisposition::TimedOut
                            | BackgroundDisposition::Unknown => ProcessSettlementBasis::Unproven,
                        }
                    };
                    let process_settled =
                        basis != ProcessSettlementBasis::Unproven && output_retained;
                    let output_complete =
                        matches!(self.trigger, Trigger::Completed | Trigger::InnerTimeout);
                    let has_exit_code =
                        matches!(self.trigger, Trigger::Completed | Trigger::InnerTimeout);
                    let terminal_settled = (process_settled
                        && output_retained
                        && matches!(
                            (disposition, basis),
                            (
                                BackgroundDisposition::Completed,
                                ProcessSettlementBasis::ExecutionReturned
                            ) if output_complete && has_exit_code
                        ))
                        || (process_settled
                            && output_retained
                            && matches!(
                                (disposition, basis),
                                (
                                    BackgroundDisposition::Cancelled,
                                    ProcessSettlementBasis::BackendDropContract
                                ) | (
                                    BackgroundDisposition::Failed,
                                    ProcessSettlementBasis::AdmissionRefused
                                )
                            )
                            && !output_complete
                            && !has_exit_code)
                        || (process_settled
                            && output_retained
                            && !self.obs_incomplete
                            && matches!(
                                (disposition, basis),
                                (
                                    BackgroundDisposition::TimedOut,
                                    ProcessSettlementBasis::BackendDropContract
                                )
                            )
                            && !output_complete
                            && !has_exit_code);
                    next.push(Self {
                        phase: Phase::Settled,
                        deadline: self.deadline,
                        trigger: self.trigger,
                        obs_incomplete: self.obs_incomplete,
                        output_retained,
                        disposition: Some(disposition),
                        basis: Some(basis),
                        process_settled,
                        output_complete,
                        has_exit_code,
                        debt_open: !terminal_settled,
                    });
                }
            }
            Phase::Settled => {
                if !self.debt_open {
                    let mut restarted = Self::init();
                    restarted.deadline = self.deadline;
                    next.push(restarted);
                }
            }
        }
        next
    }
}

#[test]
fn exhaustive_background_timeout_settlement_bfs_preserves_all_invariants() {
    // Verify production timeout constants satisfy strict monotonicity.
    const {
        assert!(BG_MIN_EXECUTION_TIMEOUT_MS < BG_EXECUTION_TIMEOUT_MS);
        assert!(BG_EXECUTION_TIMEOUT_MS < BG_MAX_EXECUTION_TIMEOUT_MS);
        assert!(BG_SANDBOX_TIMEOUT_HEADROOM_MS >= 1_000);
    }

    let mut visited = HashSet::new();
    let mut queue = VecDeque::new();
    let init = ModelState::init();
    visited.insert(init);
    queue.push_back(init);

    let mut settled_states = 0usize;
    let mut clean_outer_timeout_witnesses = 0usize;
    let mut fail_closed_witnesses = 0usize;

    while let Some(state) = queue.pop_front() {
        state.check_invariants();
        if state.phase == Phase::Settled {
            settled_states += 1;
            if state.trigger == Trigger::OuterTimeout
                && !state.obs_incomplete
                && state.output_retained
            {
                clean_outer_timeout_witnesses += 1;
            }
            if state.debt_open {
                fail_closed_witnesses += 1;
            }
        }
        for succ in state.successors() {
            if visited.insert(succ) {
                queue.push_back(succ);
            }
        }
    }

    assert!(
        visited.len() >= 50,
        "expected rich reachable state space, got {}",
        visited.len()
    );
    assert!(settled_states > 0);
    assert_eq!(
        clean_outer_timeout_witnesses,
        usize::from(MAX_DEADLINE_UNITS),
        "every valid deadline level must have a clean outer timeout settlement witness"
    );
    assert!(
        fail_closed_witnesses > 0,
        "must explore fail-closed states (incomplete observation / lost output / inner timeout)"
    );
}

#[test]
fn adversarial_payload_cross_product_never_forges_timeout_settlement() {
    use crate::fact_control::background_terminal_settled;

    // Every malformed combination on `timed_out: true` MUST return false.
    let bad_cases = [
        // Completed with timed_out: true must never settle
        serde_json::json!({
            "disposition": "completed",
            "process_settlement_basis": "execution_returned",
            "process_settled": true,
            "execution_future_released": true,
            "output_facts_retained": true,
            "observation_incomplete": false,
            "timed_out": true,
            "cancelled": false,
            "output_complete": true,
            "exit_code": 0,
        }),
        // TimedOut with Unproven basis must never settle
        serde_json::json!({
            "disposition": "timed_out",
            "process_settlement_basis": "unproven",
            "process_settled": false,
            "execution_future_released": true,
            "output_facts_retained": true,
            "observation_incomplete": false,
            "timed_out": true,
            "cancelled": false,
            "output_complete": true,
            "exit_code": 124,
        }),
        // TimedOut with BackendDropContract but observation_incomplete: true
        serde_json::json!({
            "disposition": "timed_out",
            "process_settlement_basis": "backend_drop_contract",
            "process_settled": true,
            "execution_future_released": true,
            "output_facts_retained": true,
            "observation_incomplete": true,
            "timed_out": true,
            "cancelled": false,
            "output_complete": false,
            "exit_code": null,
        }),
        // TimedOut with BackendDropContract but output_facts_retained: false
        serde_json::json!({
            "disposition": "timed_out",
            "process_settlement_basis": "backend_drop_contract",
            "process_settled": true,
            "execution_future_released": true,
            "output_facts_retained": false,
            "observation_incomplete": false,
            "timed_out": true,
            "cancelled": false,
            "output_complete": false,
            "exit_code": null,
        }),
        // TimedOut with BackendDropContract but fabricated exit_code or output_complete
        serde_json::json!({
            "disposition": "timed_out",
            "process_settlement_basis": "backend_drop_contract",
            "process_settled": true,
            "execution_future_released": true,
            "output_facts_retained": true,
            "observation_incomplete": false,
            "timed_out": true,
            "cancelled": false,
            "output_complete": false,
            "exit_code": 124,
        }),
        serde_json::json!({
            "disposition": "timed_out",
            "process_settlement_basis": "backend_drop_contract",
            "process_settled": true,
            "execution_future_released": true,
            "output_facts_retained": true,
            "observation_incomplete": false,
            "timed_out": true,
            "cancelled": false,
            "output_complete": true,
            "exit_code": null,
        }),
    ];
    for (idx, payload) in bad_cases.iter().enumerate() {
        assert!(
            !background_terminal_settled(payload),
            "adversarial case {idx} falsely settled: {payload}"
        );
    }

    // Valid outer-deadline BackendDropContract timeout MUST settle cleanly.
    let valid_outer_timeout = serde_json::json!({
        "disposition": "timed_out",
        "process_settlement_basis": "backend_drop_contract",
        "process_settled": true,
        "execution_future_released": true,
        "output_facts_retained": true,
        "observation_incomplete": false,
        "timed_out": true,
        "cancelled": false,
        "output_complete": false,
        "exit_code": null,
    });
    assert!(background_terminal_settled(&valid_outer_timeout));
}
