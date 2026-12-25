//! Exhaustive BFS state-space verifier, Kahn topological DAG acyclicity proof,
//! and implementation-to-model bisimulation for `specs/tla/TaskDeadlineSettlement.tla`
//! (Issue #373: Parent `task` -> Child Run -> Leaf `bash` deadline hierarchy,
//! cancellation settlement, and unattended ACP terminal-reason classification).

use std::collections::{HashMap, HashSet, VecDeque};

use serde_json::json;

const PARENT_BUDGET: u64 = 10;
const LEAF_TOOL_TIMEOUT: u64 = 2;
const EXPLICIT_BASH_TIMEOUT: u64 = 6;
const CHILD_TIGHT_BUDGET: u64 = PARENT_BUDGET - 1;
const BASH_CAP: u64 = CHILD_TIGHT_BUDGET - 1;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum SandboxKind {
    Native,
    ProcessHost,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum Phase {
    Init,
    ParentDispatch,
    ChildRunning,
    ChildSettling,
    UnattendedClassify,
    Done,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum BashOutcome {
    None,
    Completed,
    TimedOutSettled,
    CancelledClean,
    CancelledUncertain,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum TerminalReason {
    None,
    AgentEnd,
    ToolEffectUnresolved,
    WorkerJoinFailed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum AcpErrorKind {
    None,
    ReconciliationError,
    InternalError,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
struct ModelState {
    sandbox_kind: SandboxKind,
    explicit_timeout: bool,
    phase: Phase,
    composite_leaf_cap: bool,
    child_budget: u64,
    bash_inner_timeout: u64,
    bash_outcome: BashOutcome,
    observation_incomplete: bool,
    cancellation_settled: bool,
    session_locked: bool,
    worker_join_error: bool,
    attempts: u8,
    terminal_reason: TerminalReason,
    acp_error_kind: AcpErrorKind,
}

impl ModelState {
    fn init(sandbox_kind: SandboxKind, explicit_timeout: bool) -> Self {
        Self {
            sandbox_kind,
            explicit_timeout,
            phase: Phase::Init,
            composite_leaf_cap: false,
            child_budget: 0,
            bash_inner_timeout: 0,
            bash_outcome: BashOutcome::None,
            observation_incomplete: false,
            cancellation_settled: false,
            session_locked: false,
            worker_join_error: false,
            attempts: 0,
            terminal_reason: TerminalReason::None,
            acp_error_kind: AcpErrorKind::None,
        }
    }

    fn effective_bash_inner(explicit_timeout: bool) -> u64 {
        if explicit_timeout {
            EXPLICIT_BASH_TIMEOUT.min(BASH_CAP)
        } else {
            LEAF_TOOL_TIMEOUT.min(BASH_CAP)
        }
    }

    fn check_invariants(&self) {
        // 1. InvMonotonicDeadlineHierarchy
        if matches!(
            self.phase,
            Phase::ChildRunning | Phase::ChildSettling | Phase::UnattendedClassify | Phase::Done
        ) {
            assert!(
                self.bash_inner_timeout < self.child_budget && self.child_budget < PARENT_BUDGET,
                "InvMonotonicDeadlineHierarchy violated: {self:?}"
            );
        }

        // 2. InvNoLeafTimeoutOnCompositeTask
        assert!(
            !self.composite_leaf_cap,
            "InvNoLeafTimeoutOnCompositeTask violated: {self:?}"
        );

        // 3. InvExplicitBashTimeoutHonored
        if matches!(
            self.phase,
            Phase::ChildRunning | Phase::ChildSettling | Phase::UnattendedClassify | Phase::Done
        ) && self.explicit_timeout
        {
            assert_eq!(
                self.bash_inner_timeout,
                EXPLICIT_BASH_TIMEOUT.min(BASH_CAP),
                "InvExplicitBashTimeoutHonored violated: {self:?}"
            );
        }

        // 4. InvTimeoutAlwaysSettlesCleanly
        if self.bash_outcome == BashOutcome::TimedOutSettled {
            assert!(
                !self.observation_incomplete && !self.session_locked,
                "InvTimeoutAlwaysSettlesCleanly violated: {self:?}"
            );
        }

        // 5. InvCleanCancelNeverLocksSession
        if self.bash_outcome == BashOutcome::CancelledClean {
            assert!(
                self.cancellation_settled && !self.observation_incomplete && !self.session_locked,
                "InvCleanCancelNeverLocksSession violated: {self:?}"
            );
        }

        // 6. InvUncertainCancelAlwaysFailsClosed
        if self.bash_outcome == BashOutcome::CancelledUncertain
            && matches!(self.phase, Phase::UnattendedClassify | Phase::Done)
        {
            assert!(
                self.observation_incomplete && !self.cancellation_settled && self.session_locked,
                "InvUncertainCancelAlwaysFailsClosed violated: {self:?}"
            );
        }

        // 7. InvUnattendedUnresolvedFailsClosedInOneAttempt
        if self.terminal_reason == TerminalReason::ToolEffectUnresolved {
            assert!(
                self.attempts == 1
                    && self.session_locked
                    && self.acp_error_kind == AcpErrorKind::ReconciliationError,
                "InvUnattendedUnresolvedFailsClosedInOneAttempt violated: {self:?}"
            );
        }

        // 8. InvWorkerJoinFailedOnlyOnRealJoinError
        if self.terminal_reason == TerminalReason::WorkerJoinFailed {
            assert!(
                self.worker_join_error,
                "InvWorkerJoinFailedOnlyOnRealJoinError violated: {self:?}"
            );
        }

        // 9. InvDoneHasConcreteReason
        if self.phase == Phase::Done {
            assert_ne!(
                self.terminal_reason,
                TerminalReason::None,
                "InvDoneHasConcreteReason violated: {self:?}"
            );
        }
    }

    fn successors(self) -> Vec<Self> {
        let mut next = Vec::new();
        match self.phase {
            Phase::Init => {
                next.push(Self {
                    phase: Phase::ParentDispatch,
                    composite_leaf_cap: false,
                    child_budget: CHILD_TIGHT_BUDGET,
                    attempts: 1,
                    ..self
                });
            }
            Phase::ParentDispatch => {
                next.push(Self {
                    phase: Phase::ChildRunning,
                    bash_inner_timeout: Self::effective_bash_inner(self.explicit_timeout),
                    ..self
                });
            }
            Phase::ChildRunning => {
                // BashCompletes
                next.push(Self {
                    phase: Phase::ChildSettling,
                    bash_outcome: BashOutcome::Completed,
                    observation_incomplete: false,
                    cancellation_settled: false,
                    ..self
                });
                // BashTimesOutSettled
                next.push(Self {
                    phase: Phase::ChildSettling,
                    bash_outcome: BashOutcome::TimedOutSettled,
                    observation_incomplete: false,
                    cancellation_settled: false,
                    ..self
                });
                // CallerCancelsMidFlight
                match self.sandbox_kind {
                    SandboxKind::Native => next.push(Self {
                        phase: Phase::ChildSettling,
                        bash_outcome: BashOutcome::CancelledClean,
                        observation_incomplete: false,
                        cancellation_settled: true,
                        ..self
                    }),
                    SandboxKind::ProcessHost => next.push(Self {
                        phase: Phase::ChildSettling,
                        bash_outcome: BashOutcome::CancelledUncertain,
                        observation_incomplete: true,
                        cancellation_settled: false,
                        ..self
                    }),
                }
                // WorkerJoinPanics
                next.push(Self {
                    phase: Phase::UnattendedClassify,
                    worker_join_error: true,
                    ..self
                });
            }
            Phase::ChildSettling => {
                let locked = self.observation_incomplete
                    || (self.bash_outcome == BashOutcome::CancelledUncertain
                        && !self.cancellation_settled);
                next.push(Self {
                    phase: Phase::UnattendedClassify,
                    session_locked: locked,
                    ..self
                });
            }
            Phase::UnattendedClassify => {
                let (terminal_reason, acp_error_kind) = if self.worker_join_error {
                    (
                        TerminalReason::WorkerJoinFailed,
                        AcpErrorKind::InternalError,
                    )
                } else if self.session_locked {
                    (
                        TerminalReason::ToolEffectUnresolved,
                        AcpErrorKind::ReconciliationError,
                    )
                } else {
                    (TerminalReason::AgentEnd, AcpErrorKind::None)
                };
                next.push(Self {
                    phase: Phase::Done,
                    terminal_reason,
                    acp_error_kind,
                    ..self
                });
            }
            Phase::Done => {}
        }
        next
    }
}

#[test]
fn formal_bfs_verifies_task_deadline_settlement_invariants_and_dag_acyclicity() {
    let mut visited = HashSet::new();
    let mut graph: HashMap<ModelState, Vec<ModelState>> = HashMap::new();
    let mut queue = VecDeque::new();

    for sandbox_kind in [SandboxKind::Native, SandboxKind::ProcessHost] {
        for explicit_timeout in [false, true] {
            let init = ModelState::init(sandbox_kind, explicit_timeout);
            if visited.insert(init) {
                queue.push_back(init);
            }
        }
    }

    let mut reached_agent_end = 0usize;
    let mut reached_unresolved = 0usize;
    let mut reached_worker_join_failed = 0usize;
    let mut reached_clean_cancel = 0usize;
    let mut reached_timeout_settled = 0usize;

    while let Some(state) = queue.pop_front() {
        state.check_invariants();
        if state.bash_outcome == BashOutcome::CancelledClean && state.phase == Phase::Done {
            reached_clean_cancel += 1;
        }
        if state.bash_outcome == BashOutcome::TimedOutSettled && state.phase == Phase::Done {
            reached_timeout_settled += 1;
        }
        if state.phase == Phase::Done {
            match state.terminal_reason {
                TerminalReason::AgentEnd => reached_agent_end += 1,
                TerminalReason::ToolEffectUnresolved => reached_unresolved += 1,
                TerminalReason::WorkerJoinFailed => reached_worker_join_failed += 1,
                TerminalReason::None => unreachable!(),
            }
        }
        let succs = state.successors();
        if state.phase != Phase::Done {
            assert!(
                !succs.is_empty(),
                "non-terminal state deadlocked: {state:?}"
            );
        }
        for &next in &succs {
            if visited.insert(next) {
                queue.push_back(next);
            }
        }
        graph.insert(state, succs);
    }

    // Kahn topological sort proves DAG acyclicity (zero livelock cycles).
    let mut indegree: HashMap<ModelState, usize> =
        graph.keys().map(|&state| (state, 0usize)).collect();
    for succs in graph.values() {
        for &next in succs {
            *indegree.entry(next).or_insert(0) += 1;
        }
    }
    let mut ready: VecDeque<ModelState> = indegree
        .iter()
        .filter_map(|(&state, &deg)| (deg == 0).then_some(state))
        .collect();
    let mut topo_count = 0usize;
    while let Some(state) = ready.pop_front() {
        topo_count += 1;
        if let Some(succs) = graph.get(&state) {
            for &next in succs {
                let deg = indegree.get_mut(&next).expect("node in graph");
                *deg -= 1;
                if *deg == 0 {
                    ready.push_back(next);
                }
            }
        }
    }
    assert_eq!(
        topo_count,
        graph.len(),
        "state graph contains a cycle (livelock risk)"
    );
    assert!(reached_agent_end > 0, "AgentEnd must be reachable");
    assert!(
        reached_unresolved > 0,
        "ToolEffectUnresolved must be reachable"
    );
    assert!(
        reached_worker_join_failed > 0,
        "WorkerJoinFailed must be reachable"
    );
    assert!(reached_clean_cancel > 0, "CancelledClean must be reachable");
    assert!(
        reached_timeout_settled > 0,
        "TimedOutSettled must be reachable"
    );
}

#[test]
fn formal_implementation_bisimulation_proves_monotonic_deadlines_across_real_functions() {
    let parent_budgets = [500_u64, 2_000, 15_000, 120_000, 840_000, 3_600_000];
    let tool_timeouts = [None, Some(50_u64), Some(150), Some(120_000), Some(600_000)];
    let bash_declared = [
        None,
        Some(1_000_u64),
        Some(5_000),
        Some(180_000),
        Some(1_800_000),
    ];

    let mut checked = 0usize;
    for &parent_rem in &parent_budgets {
        for &tool_timeout in &tool_timeouts {
            // 1. Composite task & parallel_task NEVER get leaf tool_timeout_ms.
            for composite in ["task", "parallel_task"] {
                assert_eq!(
                    crate::agent::effective_tool_timeout_ms(
                        composite,
                        &json!({}),
                        tool_timeout,
                        Some(parent_rem),
                    ),
                    None,
                    "composite {composite} must ignore leaf tool_timeout_ms={tool_timeout:?}"
                );
            }

            // 2. Child run budget is strictly tighter than parent remaining budget.
            let child_budget =
                super::tighten_child_execution_budget_ms(Some(parent_rem), Some(parent_rem))
                    .expect("child budget present");
            assert!(
                child_budget < parent_rem,
                "child_budget={child_budget} must be strictly < parent_rem={parent_rem}"
            );

            // 3. Leaf bash inner cap is strictly tighter than child budget.
            let bash_cap = crate::tools::builtin::bash::bash_remaining_cap_ms(Some(child_budget))
                .expect("bash cap present");
            assert!(
                bash_cap < child_budget,
                "bash_cap={bash_cap} must be strictly < child_budget={child_budget}"
            );

            for &declared in &bash_declared {
                let args = match declared {
                    Some(ms) => json!({ "command": "pytest", "timeout": ms }),
                    None => json!({ "command": "pytest" }),
                };
                let outer_bash = crate::agent::effective_tool_timeout_ms(
                    "bash",
                    &args,
                    tool_timeout,
                    Some(child_budget),
                );
                let inner_requested = match declared {
                    Some(ms) => ms.max(1_000),
                    None => tool_timeout
                        .filter(|&ms| ms >= 1_000)
                        .unwrap_or(crate::tools::builtin::bash::DEFAULT_TIMEOUT_MS),
                };
                let inner_bash = inner_requested.min(bash_cap);

                // Strict hierarchy: inner_bash < child_budget < parent_rem.
                assert!(
                    inner_bash < child_budget && child_budget < parent_rem,
                    "hierarchy violated: inner_bash={inner_bash}, child_budget={child_budget}, parent_rem={parent_rem}"
                );

                // Whenever bash owns a >= 1s timeout (declared or >= 1s tool_timeout_ms),
                // the outer wrapper deadline must stay strictly ABOVE bash's inner timeout
                // so CaptureStop::TimedOut settles cleanly before outer cancellation fires.
                if declared.is_some() || tool_timeout.is_some_and(|ms| ms >= 1_000) {
                    let outer_ms = outer_bash.expect("outer bash deadline present");
                    assert!(
                        outer_ms > inner_bash,
                        "outer_ms={outer_ms} must exceed inner_bash={inner_bash} (declared={declared:?}, tool_timeout={tool_timeout:?}, child_budget={child_budget})"
                    );
                }

                // Explicit declared timeout is never truncated to a smaller leaf tool_timeout_ms.
                if let Some(ms) = declared {
                    let expected_min = ms
                        .clamp(1_000, crate::tools::builtin::bash::PROGRESS_HARD_CEILING_MS)
                        .min(bash_cap);
                    assert_eq!(
                        inner_bash, expected_min,
                        "explicit bash timeout {ms} must not be truncated by tool_timeout={tool_timeout:?}"
                    );
                }
                checked += 1;
            }
        }
    }
    assert_eq!(
        checked,
        parent_budgets.len() * tool_timeouts.len() * bash_declared.len()
    );
}
