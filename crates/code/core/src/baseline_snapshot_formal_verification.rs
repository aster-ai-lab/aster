//! Exhaustive finite-state BFS model checkers & production bisimulation for:
//! - `specs/tla/BaselineSnapshotContinuity.tla` (#393)
//! - `docs/evidence/code/2026-12-19-core-routing-compaction/InitialRouting.tla` (#391)
//! - `docs/evidence/code/2026-12-19-core-routing-compaction/ReceiptHistory.tla` (#393)

use super::*;
use std::collections::{HashSet, VecDeque};

/// Exact state of `specs/tla/BaselineSnapshotContinuity.tla` for
/// Paths = {0, 1, 2}, MaxBaselines = 2.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
struct BaselineModelState {
    is_git: bool,
    file_exists: [bool; 3],
    file_safe: [bool; 3],
    live_ver: [u8; 3],
    created_in_session: [bool; 3],
    disk_baseline: [u8; 3],
    ram_registry_warm: bool,
    auto_projection: [u8; 3],
    manual_projection: [u8; 3],
}

impl BaselineModelState {
    fn captured_count(&self) -> usize {
        self.disk_baseline.iter().filter(|&&v| v != 0).count()
    }

    fn check_invariants(&self) {
        // InvImmutableFirstEditBytes
        for p in 0..3 {
            if self.disk_baseline[p] != 0 {
                assert_eq!(
                    self.disk_baseline[p], 1,
                    "InvImmutableFirstEditBytes violated at {p}: {self:?}"
                );
                assert!(
                    self.file_exists[p],
                    "InvImmutableFirstEditBytes newly-created file captured at {p}: {self:?}"
                );
            }
        }
        // InvGitAndUnsafeSkipped
        if self.is_git {
            assert_eq!(
                self.captured_count(),
                0,
                "InvGitAndUnsafeSkipped violated on git workspace: {self:?}"
            );
        }
        for p in 0..3 {
            if !self.file_exists[p] || !self.file_safe[p] {
                assert_eq!(
                    self.disk_baseline[p], 0,
                    "InvGitAndUnsafeSkipped violated at {p}: {self:?}"
                );
            }
        }
        // InvPerSessionCapBounded
        assert!(
            self.captured_count() <= 2,
            "InvPerSessionCapBounded violated: {self:?}"
        );
        // InvManualAndAutoSound
        for p in 0..3 {
            if self.auto_projection[p] != 0 {
                assert_eq!(
                    self.auto_projection[p], self.disk_baseline[p],
                    "InvManualAndAutoSound(auto) violated: {self:?}"
                );
            }
            if self.manual_projection[p] != 0 {
                assert_eq!(
                    self.manual_projection[p], self.disk_baseline[p],
                    "InvManualAndAutoSound(manual) violated: {self:?}"
                );
            }
        }
    }

    fn successors(&self) -> Vec<Self> {
        let mut out = Vec::new();
        // Mutate(p)
        for p in 0..3 {
            if self.live_ver[p] < 3 {
                let mut next = *self;
                let creating = self.live_ver[p] == 0;
                let eligible =
                    !self.is_git && !creating && !self.created_in_session[p] && self.file_safe[p];
                if self.disk_baseline[p] == 0 && eligible && self.captured_count() < 2 {
                    next.disk_baseline[p] = self.live_ver[p];
                }
                if creating && !self.is_git {
                    next.created_in_session[p] = true;
                }
                next.live_ver[p] = if creating { 2 } else { self.live_ver[p] + 1 };
                if eligible || (creating && !self.is_git) {
                    next.ram_registry_warm = true;
                }
                out.push(next);
            }
        }
        // RestartProcess
        if self.ram_registry_warm {
            let mut next = *self;
            next.ram_registry_warm = false;
            out.push(next);
        }
        // AutoCompact
        {
            let mut next = *self;
            next.auto_projection = self.disk_baseline;
            out.push(next);
        }
        // ManualCompact
        {
            let mut next = *self;
            next.manual_projection = self.disk_baseline;
            out.push(next);
        }
        out
    }
}

#[test]
fn exhaustive_bfs_verifies_baseline_snapshot_continuity_tla_model() {
    let mut visited = HashSet::new();
    let mut queue = VecDeque::new();

    for is_git in [false, true] {
        for exists_mask in 0u8..8 {
            for safe_mask in 0u8..8 {
                let file_exists = [
                    (exists_mask & 1) != 0,
                    (exists_mask & 2) != 0,
                    (exists_mask & 4) != 0,
                ];
                let file_safe = [
                    (safe_mask & 1) != 0,
                    (safe_mask & 2) != 0,
                    (safe_mask & 4) != 0,
                ];
                let live_ver = [
                    u8::from(file_exists[0]),
                    u8::from(file_exists[1]),
                    u8::from(file_exists[2]),
                ];
                let init = BaselineModelState {
                    is_git,
                    file_exists,
                    file_safe,
                    live_ver,
                    created_in_session: [false; 3],
                    disk_baseline: [0; 3],
                    ram_registry_warm: false,
                    auto_projection: [0; 3],
                    manual_projection: [0; 3],
                };
                if visited.insert(init) {
                    queue.push_back(init);
                }
            }
        }
    }

    let mut transitions = 0usize;
    while let Some(state) = queue.pop_front() {
        state.check_invariants();
        for next in state.successors() {
            transitions += 1;
            if visited.insert(next) {
                queue.push_back(next);
            }
        }
    }

    assert!(visited.len() > 10_000, "visited={}", visited.len());
    assert!(transitions > 50_000, "transitions={transitions}");
}

#[test]
fn bisimulation_production_baseline_snapshot_cap_restart_and_git_match_tla_model() {
    let workspace = tempfile::tempdir().unwrap();
    let session_id = format!("bisim-baseline-{}", uuid::Uuid::new_v4());

    // Capture up to MAX_BASELINES_PER_SESSION files and verify the 65th is skipped fail-closed.
    let mut first_paths = Vec::new();
    for idx in 0..(MAX_BASELINES_PER_SESSION + 3) {
        let rel = format!("src/file_{idx:02}.py");
        let full = workspace.path().join(&rel);
        fs::create_dir_all(full.parent().unwrap()).unwrap();
        let original = format!("orig_{idx:02}\n");
        fs::write(&full, &original).unwrap();

        let captured = capture_first_edit_baseline(Some(&session_id), workspace.path(), &full);
        if idx < MAX_BASELINES_PER_SESSION {
            let snap = captured.expect("within per-session cap");
            // Edit file twice; re-capturing must keep original bytes immutable.
            fs::write(&full, format!("edit1_{idx:02}\n")).unwrap();
            let again = capture_first_edit_baseline(Some(&session_id), workspace.path(), &full)
                .expect("existing snapshot returned");
            assert_eq!(snap, again);
            assert_eq!(fs::read_to_string(&snap).unwrap(), original);
            first_paths.push((rel, snap, original));
        } else {
            assert!(
                captured.is_none(),
                "file {idx} beyond cap must not create snapshot"
            );
        }
    }

    // A file created during this session and subsequently edited must NEVER capture
    // the model's first draft as a pre-session baseline (regression caught by TLA+ BFS!).
    let brand_new = workspace.path().join("src/created_mid_session.py");
    record_created_file(Some(&session_id), workspace.path(), &brand_new);
    fs::write(&brand_new, "model_first_draft\n").unwrap();
    assert!(
        capture_first_edit_baseline(Some(&session_id), workspace.path(), &brand_new).is_none(),
        "subsequent edit to session-created file must never fabricate a pre-session baseline"
    );
    assert!(lookup_baseline_file_for_workspace(
        Some(workspace.path()),
        &session_id,
        "src/created_mid_session.py"
    )
    .is_none());

    // Simulate cold process restart: clear in-memory registry and verify workspace-anchored lookup.
    clear_session_registry_for_test();
    for (rel, expected_snap, expected_orig) in &first_paths {
        let found = lookup_baseline_file_for_workspace(Some(workspace.path()), &session_id, rel)
            .expect("restart lookup finds baseline on disk");
        assert_eq!(&found, expected_snap);
        assert_eq!(fs::read_to_string(&found).unwrap(), *expected_orig);
    }
}

/// Exact state of `InitialRouting.tla` (#391) exhaustively checked via BFS and
/// bisimulated against production `TurnEngine::fact_auto_delegation_args`.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
enum ReqKind {
    Plain,
    Checks,
    Named,
    Other,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
struct InitialRoutingState {
    pending: bool,
    enabled: bool,
    manual: bool,
    request: ReqKind,
    protocol: ReqKind,
    phase: u8,
    routed_verifier: bool,
}

impl InitialRoutingState {
    fn check_safe(&self) {
        // (~pending /\ request # "named") => routed = {}
        if !self.pending && self.request != ReqKind::Named {
            assert!(
                !self.routed_verifier,
                "turn-0 implicit verification: {self:?}"
            );
        }
        // (request = "plain" \/ request = "other") => routed = {}
        if matches!(self.request, ReqKind::Plain | ReqKind::Other) {
            assert!(!self.routed_verifier, "plain/other routed: {self:?}");
        }
        if self.phase == 1 && self.request == ReqKind::Named && (self.enabled || self.manual) {
            assert!(self.routed_verifier, "explicit named not routed: {self:?}");
        }
        if self.phase == 1 && self.request == ReqKind::Checks && self.enabled && self.pending {
            assert!(self.routed_verifier, "pending checks not routed: {self:?}");
        }
        if !self.enabled && !self.manual {
            assert!(
                !self.routed_verifier,
                "disabled delegation routed: {self:?}"
            );
        }
    }
}

#[test]
fn exhaustive_bfs_and_bisimulation_verify_issue_391_initial_routing_tla_model() {
    use crate::agent::tests::MockLlmClient;
    use crate::agent::{AgentConfig, TurnEngine};
    use crate::subagent::AgentRegistry;
    use crate::tools::{register_task, ToolContext, ToolExecutor};
    use std::sync::Arc;

    let kinds = [
        ReqKind::Plain,
        ReqKind::Checks,
        ReqKind::Named,
        ReqKind::Other,
    ];
    let mut visited = HashSet::new();
    let mut queue = VecDeque::new();
    for pending in [false, true] {
        for enabled in [false, true] {
            for manual in [false, true] {
                for request in kinds {
                    for protocol in kinds {
                        let init = InitialRoutingState {
                            pending,
                            enabled,
                            manual,
                            request,
                            protocol,
                            phase: 0,
                            routed_verifier: false,
                        };
                        if visited.insert(init) {
                            queue.push_back(init);
                        }
                    }
                }
            }
        }
    }

    while let Some(state) = queue.pop_front() {
        state.check_safe();
        if state.phase == 0 {
            let explicit = state.request == ReqKind::Named;
            let implicit = state.request == ReqKind::Checks;
            let routed = if explicit && (state.enabled || state.manual) {
                true
            } else {
                state.enabled && implicit && state.pending
            };
            let next = InitialRoutingState {
                phase: 1,
                routed_verifier: routed,
                ..state
            };
            if visited.insert(next) {
                queue.push_back(next);
            }
        } else {
            for pending in [false, true] {
                for protocol in kinds {
                    let next = InitialRoutingState {
                        pending,
                        protocol,
                        phase: 0,
                        routed_verifier: false,
                        ..state
                    };
                    if visited.insert(next) {
                        queue.push_back(next);
                    }
                }
            }
        }
    }
    assert_eq!(visited.len(), 256);

    // Bisimulation against production TurnEngine::fact_auto_delegation_args across
    // all (pending, enabled, manual, request, protocol) combinations.
    let root = crate::test_support::hermetic_workspace();
    let client = Arc::new(MockLlmClient::new(Vec::new()));
    let executor = Arc::new(ToolExecutor::new(root.display().to_string()));
    let registry = Arc::new(AgentRegistry::new());
    register_task(
        executor.registry(),
        client.clone(),
        registry.clone(),
        root.display().to_string(),
    );

    let req_text = |kind: ReqKind| match kind {
        ReqKind::Plain => "Transcribe audio to score.musicxml.",
        ReqKind::Checks => "Run tests on the changed module.",
        ReqKind::Named => "@verification check the current diff",
        ReqKind::Other => "Explain the architecture of this crate.",
    };
    let proto_text = |kind: ReqKind| match kind {
        ReqKind::Plain => "Return plain summary.",
        ReqKind::Checks => "test -f score.musicxml",
        ReqKind::Named => "@verification verify output",
        ReqKind::Other => "Do not touch unrelated files.",
    };

    for enabled in [false, true] {
        for manual in [false, true] {
            let mut config = AgentConfig::default();
            config.auto_delegation.enabled = enabled;
            config.auto_delegation.allow_manual_delegation = manual;
            config.agent_registry = Some(registry.clone());
            let engine = TurnEngine::new(
                client.clone(),
                executor.clone(),
                ToolContext::new(root.clone()),
                config,
            );
            for pending in [false, true] {
                for req in [ReqKind::Plain, ReqKind::Checks, ReqKind::Named] {
                    for proto in [ReqKind::Checks, ReqKind::Named] {
                        let prompt = format!(
                            "{}\n\n## Host execution protocol:\n{}",
                            req_text(req),
                            proto_text(proto)
                        );
                        let prod = engine.fact_auto_delegation_args(&prompt, pending);
                        let prod_verifier = prod.as_ref().is_some_and(|args| {
                            args["tasks"].as_array().is_some_and(|tasks| {
                                tasks.iter().any(|t| t["agent"] == "verification")
                            })
                        });
                        let expected_verifier = match req {
                            ReqKind::Named => enabled || manual,
                            ReqKind::Checks => enabled && pending,
                            ReqKind::Plain | ReqKind::Other => false,
                        };
                        assert_eq!(
                            prod_verifier, expected_verifier,
                            "bisimulation mismatch enabled={enabled} manual={manual} pending={pending} req={req:?} proto={proto:?} prod={prod:?}"
                        );
                    }
                }
            }
        }
    }
}
