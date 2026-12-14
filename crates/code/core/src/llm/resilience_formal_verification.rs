//! Exhaustive BFS state-space formal verifier matching
//! `specs/tla/TransportGoalResilience.tla`.
//!
//! Verifies all 10 safety & liveness/termination invariants across 100% of
//! reachable states (plus strict DAG acyclicity so no retry livelock can exist).

use std::collections::{HashMap, HashSet, VecDeque};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum Phase {
    HttpAttempt,
    SseStreaming,
    OuterRetryWait,
    GoalSliceSettling,
    GoalRecoveryWait,
    Completed,
    FailedTerminal,
    Cancelled,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum FailureKind {
    None,
    Transient5xx,
    TransientReset,
    StreamDrop,
    IdleTimeout,
    Permanent401,
    ContextOverflow,
    PermanentRefused,
    UnsettledTool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
struct ModelState {
    phase: Phase,
    http_attempt: u8,
    reset_used: u8,
    auth_reloaded: bool,
    outer_attempt: u8,
    provider_failure_recorded: bool,
    reconcile_clean: bool,
    goal_can_advance: bool,
    goal_recoveries: u8,
    last_failure: FailureKind,
    transport_refreshed: bool,
    retry_notice_emitted: bool,
    has_distinct_fallback: bool,
    leg2_used: bool,
}

const MAX_HTTP_RETRIES: u8 = 3;
const MAX_RESET_RETRIES: u8 = 2;
const MAX_OUTER_ATTEMPTS: u8 = 2;
const MAX_GOAL_RECOVERIES: u8 = 2;

impl ModelState {
    fn init(has_distinct_fallback: bool) -> Self {
        Self {
            phase: Phase::HttpAttempt,
            http_attempt: 0,
            reset_used: 0,
            auth_reloaded: false,
            outer_attempt: 1,
            provider_failure_recorded: false,
            reconcile_clean: true,
            goal_can_advance: true,
            goal_recoveries: 0,
            last_failure: FailureKind::None,
            transport_refreshed: false,
            retry_notice_emitted: false,
            has_distinct_fallback,
            leg2_used: false,
        }
    }

    fn is_terminal(self) -> bool {
        matches!(
            self.phase,
            Phase::Completed | Phase::FailedTerminal | Phase::Cancelled
        )
    }

    fn check_invariants(self) {
        assert!(
            self.reset_used <= MAX_RESET_RETRIES,
            "InvBoundedResetRetries violated: {self:?}"
        );
        assert!(
            self.http_attempt <= MAX_HTTP_RETRIES,
            "InvBoundedHttpRetries violated: {self:?}"
        );
        assert!(
            self.outer_attempt >= 1 && self.outer_attempt <= MAX_OUTER_ATTEMPTS,
            "InvBoundedOuterAttempts violated: {self:?}"
        );
        assert!(
            self.goal_recoveries <= MAX_GOAL_RECOVERIES,
            "InvBoundedGoalRecoveries violated: {self:?}"
        );
        if self.phase == Phase::Completed {
            assert!(
                !self.provider_failure_recorded,
                "InvNoStaleProviderFailure (Completed) violated: {self:?}"
            );
        }
        if matches!(
            self.last_failure,
            FailureKind::Permanent401
                | FailureKind::ContextOverflow
                | FailureKind::PermanentRefused
        ) {
            assert!(
                !self.provider_failure_recorded,
                "InvNoStaleProviderFailure (Permanent) violated: {self:?}"
            );
        }
        if !self.reconcile_clean {
            assert_ne!(
                self.phase,
                Phase::GoalRecoveryWait,
                "InvUnsettledToolNeverRecovers violated: {self:?}"
            );
        }
        if self.phase == Phase::GoalRecoveryWait {
            assert!(
                self.reconcile_clean
                    && self.provider_failure_recorded
                    && self.goal_can_advance
                    && self.goal_recoveries >= 1,
                "InvGoalRecoveryRequiresTypedTransientAndPolicy violated: {self:?}"
            );
        }
        if self.reset_used > 0 || self.last_failure == FailureKind::TransientReset {
            assert!(
                self.transport_refreshed,
                "InvTransportRefreshedOnReset violated: {self:?}"
            );
        }
        if self.http_attempt > 0 {
            assert!(
                self.retry_notice_emitted,
                "InvRetryObservability violated: {self:?}"
            );
        }
        if !self.has_distinct_fallback {
            assert!(
                !self.leg2_used,
                "InvNoRedundantSameProtocolFallback violated: {self:?}"
            );
        }
    }

    fn successors(self) -> Vec<Self> {
        let mut next = Vec::new();
        match self.phase {
            Phase::HttpAttempt => {
                // HttpHeadersOk
                next.push(Self {
                    phase: Phase::SseStreaming,
                    ..self
                });
                // HttpTransient5xxRetry / Exhaust
                if self.http_attempt < MAX_HTTP_RETRIES {
                    next.push(Self {
                        http_attempt: self.http_attempt + 1,
                        last_failure: FailureKind::Transient5xx,
                        retry_notice_emitted: true,
                        ..self
                    });
                } else {
                    next.push(Self {
                        phase: Phase::GoalSliceSettling,
                        provider_failure_recorded: true,
                        last_failure: FailureKind::Transient5xx,
                        ..self
                    });
                }
                // HttpTransientResetRetry / Exhaust
                if self.reset_used < MAX_RESET_RETRIES && self.http_attempt < MAX_HTTP_RETRIES {
                    next.push(Self {
                        reset_used: self.reset_used + 1,
                        http_attempt: self.http_attempt + 1,
                        last_failure: FailureKind::TransientReset,
                        transport_refreshed: true,
                        retry_notice_emitted: true,
                        ..self
                    });
                } else if self.has_distinct_fallback && !self.leg2_used {
                    // Protocols with a distinct non-streaming wire path may run Leg 2 once.
                    next.push(Self {
                        leg2_used: true,
                        http_attempt: 0,
                        reset_used: 0,
                        last_failure: FailureKind::TransientReset,
                        transport_refreshed: true,
                        ..self
                    });
                } else if self.outer_attempt < MAX_OUTER_ATTEMPTS {
                    next.push(Self {
                        phase: Phase::OuterRetryWait,
                        provider_failure_recorded: true,
                        last_failure: FailureKind::TransientReset,
                        transport_refreshed: true,
                        ..self
                    });
                } else {
                    next.push(Self {
                        phase: Phase::GoalSliceSettling,
                        provider_failure_recorded: true,
                        last_failure: FailureKind::TransientReset,
                        transport_refreshed: true,
                        ..self
                    });
                }
                // Http401ReloadOnce
                if !self.auth_reloaded && self.http_attempt < MAX_HTTP_RETRIES {
                    next.push(Self {
                        auth_reloaded: true,
                        http_attempt: self.http_attempt + 1,
                        retry_notice_emitted: true,
                        ..self
                    });
                }
                // Http401Permanent
                next.push(Self {
                    phase: Phase::GoalSliceSettling,
                    provider_failure_recorded: false,
                    last_failure: FailureKind::Permanent401,
                    ..self
                });
                // HttpRefusedPermanent
                next.push(Self {
                    phase: Phase::GoalSliceSettling,
                    provider_failure_recorded: false,
                    last_failure: FailureKind::PermanentRefused,
                    ..self
                });
                // UserCancel
                next.push(Self {
                    phase: Phase::Cancelled,
                    ..self
                });
            }
            Phase::SseStreaming => {
                // SseDone
                next.push(Self {
                    phase: Phase::Completed,
                    provider_failure_recorded: false,
                    goal_recoveries: 0,
                    last_failure: FailureKind::None,
                    ..self
                });
                // SseContextOverflow
                next.push(Self {
                    phase: Phase::GoalSliceSettling,
                    provider_failure_recorded: false,
                    last_failure: FailureKind::ContextOverflow,
                    ..self
                });
                // SseTransientDropOrTimeout
                for kind in [FailureKind::StreamDrop, FailureKind::IdleTimeout] {
                    if self.outer_attempt < MAX_OUTER_ATTEMPTS {
                        next.push(Self {
                            phase: Phase::OuterRetryWait,
                            provider_failure_recorded: true,
                            last_failure: kind,
                            ..self
                        });
                    } else {
                        next.push(Self {
                            phase: Phase::GoalSliceSettling,
                            provider_failure_recorded: true,
                            last_failure: kind,
                            ..self
                        });
                    }
                }
                // UserCancel
                next.push(Self {
                    phase: Phase::Cancelled,
                    ..self
                });
            }
            Phase::OuterRetryWait => {
                // OuterRetryStart
                next.push(Self {
                    phase: Phase::HttpAttempt,
                    outer_attempt: self.outer_attempt + 1,
                    http_attempt: 0,
                    reset_used: 0,
                    auth_reloaded: false,
                    leg2_used: false,
                    ..self
                });
                // UserCancel
                next.push(Self {
                    phase: Phase::Cancelled,
                    ..self
                });
            }
            Phase::GoalSliceSettling => {
                // SliceSettleUnsettledTool
                next.push(Self {
                    reconcile_clean: false,
                    phase: Phase::FailedTerminal,
                    last_failure: FailureKind::UnsettledTool,
                    ..self
                });
                // HostPolicyStopsAdvance
                if self.goal_can_advance {
                    next.push(Self {
                        goal_can_advance: false,
                        ..self
                    });
                }
                // SliceSettleAutoRecover vs FailClosed
                if self.reconcile_clean
                    && self.provider_failure_recorded
                    && self.goal_can_advance
                    && self.goal_recoveries < MAX_GOAL_RECOVERIES
                {
                    next.push(Self {
                        phase: Phase::GoalRecoveryWait,
                        goal_recoveries: self.goal_recoveries + 1,
                        ..self
                    });
                } else {
                    next.push(Self {
                        phase: Phase::FailedTerminal,
                        ..self
                    });
                }
            }
            Phase::GoalRecoveryWait => {
                // GoalRecoveryResume
                next.push(Self {
                    phase: Phase::HttpAttempt,
                    http_attempt: 0,
                    reset_used: 0,
                    auth_reloaded: false,
                    outer_attempt: 1,
                    provider_failure_recorded: false,
                    last_failure: FailureKind::None,
                    leg2_used: false,
                    ..self
                });
                // UserCancel
                next.push(Self {
                    phase: Phase::Cancelled,
                    ..self
                });
            }
            Phase::Completed | Phase::FailedTerminal | Phase::Cancelled => {}
        }
        next
    }
}

#[test]
fn formal_bfs_verifies_all_transport_and_goal_resilience_invariants_and_acyclicity() {
    for has_distinct_fallback in [false, true] {
        let init = ModelState::init(has_distinct_fallback);
        let mut visited: HashSet<ModelState> = HashSet::new();
        let mut graph: HashMap<ModelState, Vec<ModelState>> = HashMap::new();
        let mut queue = VecDeque::new();
        visited.insert(init);
        queue.push_back(init);

        let mut total_transitions = 0usize;
        let mut reached_completed = 0usize;
        let mut reached_failed_terminal = 0usize;
        let mut reached_cancelled = 0usize;
        let mut reached_goal_recovery = 0usize;
        let mut reached_transport_refresh = 0usize;
        let mut reached_retry_notice = 0usize;
        let mut reached_leg2 = 0usize;

        while let Some(state) = queue.pop_front() {
            state.check_invariants();
            if state.transport_refreshed {
                reached_transport_refresh += 1;
            }
            if state.retry_notice_emitted {
                reached_retry_notice += 1;
            }
            if state.leg2_used {
                reached_leg2 += 1;
            }
            match state.phase {
                Phase::Completed => reached_completed += 1,
                Phase::FailedTerminal => reached_failed_terminal += 1,
                Phase::Cancelled => reached_cancelled += 1,
                Phase::GoalRecoveryWait => reached_goal_recovery += 1,
                _ => {}
            }
            let succs = state.successors();
            if !state.is_terminal() {
                assert!(
                    !succs.is_empty(),
                    "deadlock in non-terminal state: {state:?}"
                );
            }
            total_transitions += succs.len();
            for &next in &succs {
                if visited.insert(next) {
                    queue.push_back(next);
                }
            }
            graph.insert(state, succs);
        }

        // Prove strict DAG acyclicity via Kahn's topological sort (0 livelock cycles).
        let mut indegree: HashMap<ModelState, usize> = visited.iter().map(|&s| (s, 0)).collect();
        for succs in graph.values() {
            for &next in succs {
                *indegree.get_mut(&next).expect("visited state") += 1;
            }
        }
        let mut zero_in: VecDeque<ModelState> = indegree
            .iter()
            .filter_map(|(&s, &deg)| (deg == 0).then_some(s))
            .collect();
        let mut sorted = 0usize;
        while let Some(node) = zero_in.pop_front() {
            sorted += 1;
            if let Some(succs) = graph.get(&node) {
                for &next in succs {
                    let deg = indegree.get_mut(&next).expect("visited state");
                    *deg -= 1;
                    if *deg == 0 {
                        zero_in.push_back(next);
                    }
                }
            }
        }
        assert_eq!(
            sorted,
            visited.len(),
            "InvTerminationNoLivelock violated: cycle detected in retry/recovery state graph"
        );

        // Prove every reachable state can reach a terminal state.
        let mut reverse: HashMap<ModelState, Vec<ModelState>> = HashMap::new();
        let mut can_terminate: HashSet<ModelState> = HashSet::new();
        let mut rev_q = VecDeque::new();
        for (&u, succs) in &graph {
            if u.is_terminal() {
                can_terminate.insert(u);
                rev_q.push_back(u);
            }
            for &v in succs {
                reverse.entry(v).or_default().push(u);
            }
        }
        while let Some(node) = rev_q.pop_front() {
            if let Some(preds) = reverse.get(&node) {
                for &p in preds {
                    if can_terminate.insert(p) {
                        rev_q.push_back(p);
                    }
                }
            }
        }
        assert_eq!(
            can_terminate.len(),
            visited.len(),
            "every reachable state must have a finite path to terminal settlement"
        );

        assert!(
            visited.len() > 200,
            "model state space too small: {}",
            visited.len()
        );
        assert!(total_transitions > 500);
        assert!(reached_completed > 0);
        assert!(reached_failed_terminal > 0);
        assert!(reached_cancelled > 0);
        assert!(reached_goal_recovery > 0);
        assert!(reached_transport_refresh > 0);
        assert!(reached_retry_notice > 0);
        assert_eq!(reached_leg2 > 0, has_distinct_fallback);
    }
}
