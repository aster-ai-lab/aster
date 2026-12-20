//! Exhaustive BFS state-space model checker and implementation-to-model
//! bisimulation for `specs/tla/DeterministicPreCompactSnapshot.tla`.

use super::*;
use crate::compaction::{compact_messages_deterministic, CompactionBudget, CompactionSource};
use crate::llm::{ContentBlock, Message};
use crate::tools::ArtifactStore;
use std::collections::{HashSet, VecDeque};

const MAX_MODEL_BUDGET: u8 = 5;

#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
enum ModelMode {
    Llm,
    DeterministicSnapshot,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
enum ErrState {
    None,
    Unresolved,
    Resolved,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
enum ModelPhase {
    Collect,
    Admitting,
    Sealing,
    Committed,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
struct ModelState {
    mode: ModelMode,
    budget: u8,
    store_present: bool,
    source_fits: bool,
    err_a: ErrState,
    err_b: ErrState,
    /// Bit-packed demands for tiers 1..=6 (values 0..=2).
    demands: [u8; 6],
    phase: ModelPhase,
    cursor_tier: u8, // 1..=7
    bytes_used: u8,
    budget_exhausted: bool,
    admitted_mask: u8,  // bit (t-1) for t in 1..=6
    truncated_mask: u8, // bit (t-1) for t in 1..=6
    snap_err_a: bool,
    snap_err_b: bool,
    llm_calls: u8,
    obligations_sealed: bool,
    source_retained: bool,
}

impl ModelState {
    fn check_invariants(&self) {
        // 1. InvZeroLlmInDeterministicMode
        if self.mode == ModelMode::DeterministicSnapshot {
            assert_eq!(
                self.llm_calls, 0,
                "InvZeroLlmInDeterministicMode violated: {self:?}"
            );
        }

        // 2. InvStrictBudgetConservation
        assert!(
            self.bytes_used <= self.budget,
            "InvStrictBudgetConservation violated: {self:?}"
        );

        // 3. InvMonotonicTierAdmission
        for t1 in 0..6u8 {
            if (self.truncated_mask & (1 << t1)) != 0 {
                for t2 in (t1 + 1)..6u8 {
                    assert_eq!(
                        self.admitted_mask & (1 << t2),
                        0,
                        "InvMonotonicTierAdmission violated: t1={} t2={} state={self:?}",
                        t1 + 1,
                        t2 + 1
                    );
                }
            }
        }

        // 4. InvErrorResolutionSoundness
        if self.err_a == ErrState::Resolved {
            assert!(
                !self.snap_err_a,
                "InvErrorResolutionSoundness (A) violated: {self:?}"
            );
        }
        if self.err_b == ErrState::Resolved {
            assert!(
                !self.snap_err_b,
                "InvErrorResolutionSoundness (B) violated: {self:?}"
            );
        }

        // 5. InvObligationsAlwaysSealed
        if self.phase == ModelPhase::Committed {
            assert!(
                self.obligations_sealed,
                "InvObligationsAlwaysSealed violated: {self:?}"
            );
        }

        // 6. InvSourceAttachedWhenFits
        if self.phase == ModelPhase::Committed && self.store_present && self.source_fits {
            assert!(
                self.source_retained,
                "InvSourceAttachedWhenFits violated: {self:?}"
            );
        }
    }

    fn successors(&self) -> Vec<Self> {
        let mut out = Vec::new();
        match self.phase {
            ModelPhase::Collect => {
                if self.err_a == ErrState::Unresolved {
                    let mut s = *self;
                    s.err_a = ErrState::Resolved;
                    out.push(s);
                }
                if self.err_b == ErrState::Unresolved {
                    let mut s = *self;
                    s.err_b = ErrState::Resolved;
                    out.push(s);
                }
                let mut s = *self;
                if self.mode == ModelMode::DeterministicSnapshot {
                    s.phase = ModelPhase::Admitting;
                    s.llm_calls = 0;
                } else {
                    s.phase = ModelPhase::Sealing;
                    s.llm_calls = 1;
                }
                out.push(s);
            }
            ModelPhase::Admitting => {
                let t = self.cursor_tier;
                debug_assert!((1..=6).contains(&t));
                let idx = (t - 1) as usize;
                let demand = if t == 2 {
                    u8::from(self.err_a == ErrState::Unresolved)
                        + u8::from(self.err_b == ErrState::Unresolved)
                } else {
                    self.demands[idx]
                };
                let rem = self.budget - self.bytes_used;
                let mut s = *self;
                s.cursor_tier = t + 1;
                s.phase = if t == 6 {
                    ModelPhase::Sealing
                } else {
                    ModelPhase::Admitting
                };
                if demand > 0 {
                    if self.budget_exhausted || rem == 0 {
                        s.budget_exhausted = true;
                        s.truncated_mask |= 1 << idx;
                    } else if demand <= rem {
                        s.bytes_used += demand;
                        s.admitted_mask |= 1 << idx;
                        if t == 2 {
                            s.snap_err_a = self.err_a == ErrState::Unresolved;
                            s.snap_err_b = self.err_b == ErrState::Unresolved;
                        }
                    } else {
                        s.bytes_used += rem;
                        s.budget_exhausted = true;
                        s.admitted_mask |= 1 << idx;
                        s.truncated_mask |= 1 << idx;
                        if t == 2 {
                            if self.err_a == ErrState::Unresolved {
                                s.snap_err_a = true;
                            } else if self.err_b == ErrState::Unresolved {
                                s.snap_err_b = true;
                            }
                        }
                    }
                }
                out.push(s);
            }
            ModelPhase::Sealing => {
                let mut s = *self;
                s.phase = ModelPhase::Committed;
                s.obligations_sealed = true;
                s.source_retained = self.store_present && self.source_fits;
                out.push(s);
            }
            ModelPhase::Committed => {}
        }
        out
    }
}

#[test]
fn exhaustive_bfs_verifies_deterministic_precompact_snapshot_tla_model() {
    // Representative demand vectors covering empty, sparse, tight, and saturated tiers.
    let demand_profiles: [[u8; 6]; 6] = [
        [0, 0, 0, 0, 0, 0],
        [1, 0, 1, 1, 1, 1],
        [1, 0, 2, 2, 2, 2],
        [2, 0, 2, 0, 2, 0],
        [0, 0, 0, 2, 2, 2],
        [1, 0, 1, 0, 0, 2],
    ];

    let mut visited: HashSet<ModelState> = HashSet::new();
    let mut queue: VecDeque<ModelState> = VecDeque::new();

    for mode in [ModelMode::Llm, ModelMode::DeterministicSnapshot] {
        for budget in 1..=MAX_MODEL_BUDGET {
            for store_present in [false, true] {
                for source_fits in [false, true] {
                    for err_a in [ErrState::None, ErrState::Unresolved] {
                        for err_b in [ErrState::None, ErrState::Unresolved] {
                            for demands in demand_profiles {
                                let init = ModelState {
                                    mode,
                                    budget,
                                    store_present,
                                    source_fits,
                                    err_a,
                                    err_b,
                                    demands,
                                    phase: ModelPhase::Collect,
                                    cursor_tier: 1,
                                    bytes_used: 0,
                                    budget_exhausted: false,
                                    admitted_mask: 0,
                                    truncated_mask: 0,
                                    snap_err_a: false,
                                    snap_err_b: false,
                                    llm_calls: 0,
                                    obligations_sealed: false,
                                    source_retained: false,
                                };
                                if visited.insert(init) {
                                    queue.push_back(init);
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    let mut committed_deterministic = 0usize;
    let mut committed_llm = 0usize;
    let mut observed_truncation = 0usize;
    let mut observed_resolved_err = 0usize;
    let mut transitions = 0usize;

    while let Some(state) = queue.pop_front() {
        state.check_invariants();
        if state.phase == ModelPhase::Committed {
            match state.mode {
                ModelMode::DeterministicSnapshot => committed_deterministic += 1,
                ModelMode::Llm => committed_llm += 1,
            }
            if state.truncated_mask != 0 {
                observed_truncation += 1;
            }
            if state.err_a == ErrState::Resolved || state.err_b == ErrState::Resolved {
                observed_resolved_err += 1;
            }
        } else {
            let succs = state.successors();
            assert!(!succs.is_empty(), "deadlock in {state:?}");
            for succ in succs {
                transitions += 1;
                if visited.insert(succ) {
                    queue.push_back(succ);
                }
            }
        }
    }

    assert!(committed_deterministic > 0);
    assert!(committed_llm > 0);
    assert!(observed_truncation > 0);
    assert!(observed_resolved_err > 0);
    assert!(
        visited.len() > 10_000 && transitions > 10_000,
        "unexpectedly small state space: {} states, {} transitions",
        visited.len(),
        transitions
    );
}

#[tokio::test]
async fn bisimulation_production_deterministic_snapshot_matches_tla_model() {
    let artifact_uri = format!("aster://tool-output/bash/{}", "e".repeat(64));

    for resolve_a in [false, true] {
        for resolve_b in [false, true] {
            let mut messages = vec![
                Message::user(
                    "Deliver feature X.\nMust not: leak secrets.\nRequired steps:\n- [ ] Pass verification",
                ),
                Message {
                    role: "assistant".into(),
                    content: vec![ContentBlock::ToolUse {
                        id: "c1".into(),
                        name: "bash".into(),
                        input: serde_json::json!({"command": "cargo test alpha"}),
                    }],
                    ..Message::assistant("")
                },
                Message::tool_result(
                    "c1",
                    &format!("alpha failed\n[Full output artifact: {artifact_uri}]"),
                    true,
                ),
                Message {
                    role: "assistant".into(),
                    content: vec![ContentBlock::ToolUse {
                        id: "c2".into(),
                        name: "bash".into(),
                        input: serde_json::json!({"command": "cargo test beta"}),
                    }],
                    ..Message::assistant("")
                },
                Message::tool_result("c2", "beta failed", true),
                Message {
                    role: "assistant".into(),
                    content: vec![ContentBlock::ToolUse {
                        id: "c3".into(),
                        name: "edit".into(),
                        input: serde_json::json!({"file_path": "src/lib.rs"}),
                    }],
                    ..Message::assistant("")
                },
                Message::tool_result("c3", "ok", false),
            ];

            if resolve_a {
                messages.push(Message {
                    role: "assistant".into(),
                    content: vec![ContentBlock::ToolUse {
                        id: "c4".into(),
                        name: "bash".into(),
                        input: serde_json::json!({"command": "cargo test alpha"}),
                    }],
                    ..Message::assistant("")
                });
                messages.push(Message::tool_result("c4", "ok", false));
            }
            if resolve_b {
                messages.push(Message {
                    role: "assistant".into(),
                    content: vec![ContentBlock::ToolUse {
                        id: "c5".into(),
                        name: "bash".into(),
                        input: serde_json::json!({"command": "cargo test beta"}),
                    }],
                    ..Message::assistant("")
                });
                messages.push(Message::tool_result("c5", "ok", false));
            }
            messages.push(Message::user("Continue next step."));

            let events = extract_session_events_from_messages(&messages);
            let expected_unresolved = usize::from(!resolve_a) + usize::from(!resolve_b);
            assert_eq!(events.unresolved_errors.len(), expected_unresolved);
            assert_eq!(
                events.resolved_error_count,
                usize::from(resolve_a) + usize::from(resolve_b)
            );

            for max_bytes in [256usize, 512, 2_048] {
                let snap_budget = DeterministicSnapshotBudget::new(max_bytes).unwrap();
                let snap = render_deterministic_snapshot(&events, Some("Focus"), snap_budget);
                assert!(snap.body.len() <= max_bytes);
                if let Some(first_trunc) = snap.report.tiers_truncated.iter().copied().min() {
                    for &admitted in &snap.report.tiers_included {
                        assert!(admitted <= first_trunc);
                    }
                }
                if resolve_a {
                    assert!(!snap.body.contains("alpha failed"));
                }
                if resolve_b {
                    assert!(!snap.body.contains("beta failed"));
                }
            }

            let store = ArtifactStore::new();
            let comp_budget = CompactionBudget::for_auto_compaction(16_384, 0.8, 0)
                .with_mode(CompactionModeV1::DeterministicSnapshot)
                .with_snapshot_budget(DeterministicSnapshotBudget::default());
            let original = CompactionSource::from_messages(Some(&store), &messages)
                .await
                .unwrap();
            let compacted = compact_messages_deterministic(
                "bisim-session",
                &messages,
                comp_budget,
                Some("Focus"),
                None,
                original,
            )
            .await
            .unwrap()
            .expect("compacted");
            assert!(compacted.summary.contains("Must not: leak secrets."));
            assert!(compacted.summary.contains("Pass verification"));
            assert!(compacted
                .summary
                .contains("aster://tool-output/compaction/"));
        }
    }
}

/// Exact state of `specs/tla/CompactionConfigPrecedence.tla` cross-checked
/// against production `CompactionConfig::resolve` and
/// `CompactionModeV1::validate_call_overrides`.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
enum TriMode {
    None,
    Llm,
    Det,
}

impl TriMode {
    fn to_option(self) -> Option<CompactionModeV1> {
        match self {
            Self::None => None,
            Self::Llm => Some(CompactionModeV1::Llm),
            Self::Det => Some(CompactionModeV1::DeterministicSnapshot),
        }
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
enum BudgetInput {
    None,
    Valid(usize),
    Invalid(usize),
}

impl BudgetInput {
    fn to_option(self) -> Option<usize> {
        match self {
            Self::None => None,
            Self::Valid(v) | Self::Invalid(v) => Some(v),
        }
    }

    fn is_invalid(self) -> bool {
        matches!(self, Self::Invalid(_))
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
enum RpcModeInput {
    None,
    Llm,
    Det,
    Unknown,
}

impl RpcModeInput {
    fn as_raw(self) -> Option<&'static str> {
        match self {
            Self::None => None,
            Self::Llm => Some("llm"),
            Self::Det => Some("deterministic_snapshot"),
            Self::Unknown => Some("hybrid_bogus"),
        }
    }
}

#[test]
fn exhaustive_bfs_and_bisimulation_verify_compaction_config_precedence_tla_model() {
    use crate::config::CompactionConfig;

    let modes = [TriMode::None, TriMode::Llm, TriMode::Det];
    let exp_budgets = [
        BudgetInput::None,
        BudgetInput::Valid(512),
        BudgetInput::Invalid(100),
    ];
    let per_budgets = [
        BudgetInput::None,
        BudgetInput::Valid(1_024),
        BudgetInput::Invalid(64),
    ];
    let acl_budgets = [
        BudgetInput::None,
        BudgetInput::Valid(4_096),
        BudgetInput::Invalid(99_999),
    ];
    let rpc_modes = [
        RpcModeInput::None,
        RpcModeInput::Llm,
        RpcModeInput::Det,
        RpcModeInput::Unknown,
    ];
    let rpc_budgets = [
        BudgetInput::None,
        BudgetInput::Valid(768),
        BudgetInput::Invalid(32),
    ];

    let mut states_checked = 0usize;
    for &exp_m in &modes {
        for &per_m in &modes {
            for &acl_m in &modes {
                for &exp_b in &exp_budgets {
                    for &per_b in &per_budgets {
                        for &acl_b in &acl_budgets {
                            let acl = if acl_m != TriMode::None || acl_b != BudgetInput::None {
                                Some(CompactionConfig {
                                    mode: acl_m.to_option().unwrap_or_default(),
                                    deterministic_snapshot_max_bytes: acl_b.to_option(),
                                })
                            } else {
                                None
                            };
                            let winning_mode = exp_m
                                .to_option()
                                .or(per_m.to_option())
                                .or(acl.map(|c| c.mode))
                                .unwrap_or(CompactionModeV1::Llm);
                            let winning_budget_input = if exp_b != BudgetInput::None {
                                exp_b
                            } else if per_b != BudgetInput::None {
                                per_b
                            } else {
                                acl_b
                            };

                            let prod_session = CompactionConfig::resolve(
                                acl,
                                per_m.to_option(),
                                per_b.to_option(),
                                exp_m.to_option(),
                                exp_b.to_option(),
                            );

                            // InvInvalidBudgetRejected + InvPrecedenceExact
                            if winning_budget_input.is_invalid() {
                                assert!(
                                    prod_session.is_err(),
                                    "invalid budget must fail closed: exp={exp_b:?} per={per_b:?} acl={acl_b:?}"
                                );
                            } else {
                                let resolved = prod_session.as_ref().expect("valid session config");
                                assert_eq!(resolved.mode, winning_mode);
                                let expected_bytes = winning_budget_input
                                    .to_option()
                                    .unwrap_or(DEFAULT_DETERMINISTIC_SNAPSHOT_MAX_BYTES);
                                assert_eq!(resolved.snapshot_budget.max_bytes(), expected_bytes);
                            }

                            for &rpc_m in &rpc_modes {
                                for &rpc_b in &rpc_budgets {
                                    states_checked += 1;
                                    let prod_rpc = CompactionModeV1::validate_call_overrides(
                                        rpc_m.as_raw(),
                                        rpc_b.to_option(),
                                    );
                                    let call_mode = match rpc_m {
                                        RpcModeInput::Llm => CompactionModeV1::Llm,
                                        RpcModeInput::Det => {
                                            CompactionModeV1::DeterministicSnapshot
                                        }
                                        RpcModeInput::None | RpcModeInput::Unknown => winning_mode,
                                    };
                                    let prod_combined_ok = match (&prod_session, &prod_rpc) {
                                        (Ok(_), Ok((_, budget_override))) => {
                                            !(budget_override.is_some()
                                                && call_mode
                                                    != CompactionModeV1::DeterministicSnapshot)
                                        }
                                        _ => false,
                                    };
                                    let tla_expected_ok = !winning_budget_input.is_invalid()
                                        && rpc_m != RpcModeInput::Unknown
                                        && !rpc_b.is_invalid()
                                        && !(rpc_b != BudgetInput::None
                                            && call_mode == CompactionModeV1::Llm);
                                    // InvInvalidRpcRejected + InvContradictoryLlmBudgetRejected
                                    assert_eq!(
                                        prod_combined_ok, tla_expected_ok,
                                        "bisimulation mismatch: exp=({exp_m:?},{exp_b:?}) per=({per_m:?},{per_b:?}) acl=({acl_m:?},{acl_b:?}) rpc=({rpc_m:?},{rpc_b:?})"
                                    );
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // 3^6 * 4 * 3 = 8,748 exhaustive combinations cross-checked against production evaluators.
    assert_eq!(states_checked, 8_748);
}
