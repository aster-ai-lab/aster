//! Exhaustive BFS state-space model checker and implementation-to-model
//! bisimulation for `specs/tla/ArtifactIntentFilterAndSearch.tla`.

use super::*;
use crate::tools::artifact_view::{bm25_search, grep, parse_artifact_target, read_page};
use crate::tools::builtin::grep::GrepOutputMode;
use crate::tools::pagination::PageRequest;
use crate::tools::{ArtifactStore, ToolArtifact, ToolContext};
use std::collections::{HashSet, VecDeque};

#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
enum Op {
    Read,
    SearchGrep,
    SearchBm25,
    SearchUnsupported,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
enum UriClass {
    All,
    ByToolValid,
    ByToolInvalid,
    SingleValid,
    SingleBadDigest,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
enum RoutePhase {
    Input,
    Classified,
    Lookup,
    Content,
    Missing,
    EmptyScope,
    RefusedFormat,
    RefusedMode,
    RefusedScope,
    RefusedStore,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
enum FilterPhase {
    Input,
    Done,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
enum ModelTier {
    None,
    Refused,
    PassThrough,
    Bm25,
    Trigram,
    Fuzzy,
    FallbackHeadTail,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
struct ModelState {
    op: Op,
    uri_class: UriClass,
    store_present: bool,
    retained: bool,
    route_phase: RoutePhase,
    looked_up: bool,
    intent_valid: bool,
    oversized: bool,
    bm25_hit: bool,
    trigram_hit: bool,
    fuzzy_hit: bool,
    budget: u8,
    filter_phase: FilterPhase,
    tier: ModelTier,
    artifact_retained: bool,
    rendered_bytes: u8,
}

impl ModelState {
    fn valid_uri_class(&self) -> bool {
        matches!(
            self.uri_class,
            UriClass::All | UriClass::ByToolValid | UriClass::SingleValid
        )
    }

    fn is_route_terminal(&self) -> bool {
        !matches!(
            self.route_phase,
            RoutePhase::Input | RoutePhase::Classified | RoutePhase::Lookup
        )
    }

    fn check_invariants(&self) {
        // 1. InvLookupOnlyForValid
        if self.looked_up {
            assert!(
                self.valid_uri_class() && self.op != Op::SearchUnsupported && self.store_present,
                "InvLookupOnlyForValid violated: {self:?}"
            );
        }

        // 2. InvIssue388BadDigestRefused
        if self.uri_class == UriClass::SingleBadDigest && self.route_phase != RoutePhase::Input {
            assert!(
                matches!(
                    self.route_phase,
                    RoutePhase::RefusedFormat | RoutePhase::RefusedMode
                ),
                "InvIssue388BadDigestRefused violated: {self:?}"
            );
        }

        // 3. InvReadRequiresSingle
        if self.op == Op::Read && self.route_phase == RoutePhase::Content {
            assert!(
                self.uri_class == UriClass::SingleValid && self.retained && self.looked_up,
                "InvReadRequiresSingle violated: {self:?}"
            );
        }

        // 4. InvUnsupportedModeRefused
        if self.op == Op::SearchUnsupported && self.route_phase != RoutePhase::Input {
            assert_eq!(
                self.route_phase,
                RoutePhase::RefusedMode,
                "InvUnsupportedModeRefused violated: {self:?}"
            );
        }

        // 5. InvMissingOnlyAfterSingleLookup
        if self.route_phase == RoutePhase::Missing {
            assert!(
                self.looked_up
                    && self.store_present
                    && self.uri_class == UriClass::SingleValid
                    && !self.retained,
                "InvMissingOnlyAfterSingleLookup violated: {self:?}"
            );
        }

        // 6. InvInvalidIntentRefused
        if self.filter_phase == FilterPhase::Done && !self.intent_valid {
            assert!(
                self.tier == ModelTier::Refused && self.rendered_bytes == 0,
                "InvInvalidIntentRefused violated: {self:?}"
            );
        }

        // 7. InvCascadePrecedence
        match self.tier {
            ModelTier::Trigram => assert!(!self.bm25_hit, "InvCascadePrecedence: {self:?}"),
            ModelTier::Fuzzy => {
                assert!(
                    !self.bm25_hit && !self.trigram_hit,
                    "InvCascadePrecedence: {self:?}"
                );
            }
            ModelTier::FallbackHeadTail => {
                assert!(
                    !self.bm25_hit && !self.trigram_hit && !self.fuzzy_hit,
                    "InvCascadePrecedence: {self:?}"
                );
            }
            _ => {}
        }

        // 8. InvArtifactRetainedWhenOversized
        if self.filter_phase == FilterPhase::Done
            && self.intent_valid
            && self.oversized
            && self.store_present
        {
            assert!(
                self.artifact_retained,
                "InvArtifactRetainedWhenOversized violated: {self:?}"
            );
        }

        // 9. InvBudgetAndNonEmpty
        if self.filter_phase == FilterPhase::Done {
            assert!(
                self.rendered_bytes <= self.budget,
                "InvBudgetAndNonEmpty (upper bound) violated: {self:?}"
            );
            if self.intent_valid && self.oversized {
                assert!(
                    self.rendered_bytes > 0,
                    "InvBudgetAndNonEmpty (non-empty) violated: {self:?}"
                );
            }
        }
    }

    fn successors(&self) -> Vec<Self> {
        let mut next = Vec::new();
        if !self.is_route_terminal() {
            let mut s = *self;
            match self.route_phase {
                RoutePhase::Input => {
                    s.route_phase = if self.op == Op::SearchUnsupported {
                        RoutePhase::RefusedMode
                    } else if matches!(
                        self.uri_class,
                        UriClass::SingleBadDigest | UriClass::ByToolInvalid
                    ) {
                        RoutePhase::RefusedFormat
                    } else if self.op == Op::Read && self.uri_class != UriClass::SingleValid {
                        RoutePhase::RefusedScope
                    } else {
                        RoutePhase::Classified
                    };
                }
                RoutePhase::Classified => {
                    s.route_phase = if self.store_present {
                        RoutePhase::Lookup
                    } else {
                        RoutePhase::RefusedStore
                    };
                }
                RoutePhase::Lookup => {
                    s.looked_up = true;
                    s.route_phase = if self.retained {
                        RoutePhase::Content
                    } else if self.uri_class == UriClass::SingleValid {
                        RoutePhase::Missing
                    } else {
                        RoutePhase::EmptyScope
                    };
                }
                _ => {}
            }
            next.push(s);
        }

        if self.filter_phase == FilterPhase::Input {
            let mut s = *self;
            s.filter_phase = FilterPhase::Done;
            if !self.intent_valid {
                s.tier = ModelTier::Refused;
                s.artifact_retained = false;
                s.rendered_bytes = 0;
            } else if !self.oversized {
                s.tier = ModelTier::PassThrough;
                s.artifact_retained = false;
                s.rendered_bytes = 1;
            } else {
                s.artifact_retained = self.store_present;
                s.tier = if self.bm25_hit {
                    ModelTier::Bm25
                } else if self.trigram_hit {
                    ModelTier::Trigram
                } else if self.fuzzy_hit {
                    ModelTier::Fuzzy
                } else {
                    ModelTier::FallbackHeadTail
                };
                s.rendered_bytes = self.budget.min(2);
            }
            next.push(s);
        }

        next
    }
}

#[test]
fn exhaustive_bfs_verifies_artifact_intent_filter_and_search_tla_model() {
    let ops = [
        Op::Read,
        Op::SearchGrep,
        Op::SearchBm25,
        Op::SearchUnsupported,
    ];
    let classes = [
        UriClass::All,
        UriClass::ByToolValid,
        UriClass::ByToolInvalid,
        UriClass::SingleValid,
        UriClass::SingleBadDigest,
    ];

    let mut visited: HashSet<ModelState> = HashSet::new();
    let mut queue: VecDeque<ModelState> = VecDeque::new();

    for op in ops {
        for uri_class in classes {
            for store_present in [false, true] {
                for retained in [false, true] {
                    for intent_valid in [false, true] {
                        for oversized in [false, true] {
                            for bm25_hit in [false, true] {
                                for trigram_hit in [false, true] {
                                    for fuzzy_hit in [false, true] {
                                        for budget in 1..=3 {
                                            let init = ModelState {
                                                op,
                                                uri_class,
                                                store_present,
                                                retained,
                                                route_phase: RoutePhase::Input,
                                                looked_up: false,
                                                intent_valid,
                                                oversized,
                                                bm25_hit,
                                                trigram_hit,
                                                fuzzy_hit,
                                                budget,
                                                filter_phase: FilterPhase::Input,
                                                tier: ModelTier::None,
                                                artifact_retained: false,
                                                rendered_bytes: 0,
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
            }
        }
    }

    let mut reached_route_terminals: HashSet<RoutePhase> = HashSet::new();
    let mut reached_tiers: HashSet<ModelTier> = HashSet::new();
    let mut transitions = 0usize;

    while let Some(state) = queue.pop_front() {
        state.check_invariants();
        if state.is_route_terminal() {
            reached_route_terminals.insert(state.route_phase);
        }
        if state.filter_phase == FilterPhase::Done {
            reached_tiers.insert(state.tier);
        }
        let succs = state.successors();
        if !state.is_route_terminal() || state.filter_phase != FilterPhase::Done {
            assert!(
                !succs.is_empty(),
                "deadlock in non-terminal state: {state:?}"
            );
        }
        for succ in succs {
            transitions += 1;
            if visited.insert(succ) {
                queue.push_back(succ);
            }
        }
    }

    // Verify full reachability of every terminal phase and every filter tier.
    for expected in [
        RoutePhase::Content,
        RoutePhase::Missing,
        RoutePhase::EmptyScope,
        RoutePhase::RefusedFormat,
        RoutePhase::RefusedMode,
        RoutePhase::RefusedScope,
        RoutePhase::RefusedStore,
    ] {
        assert!(
            reached_route_terminals.contains(&expected),
            "terminal route phase {expected:?} unreachable"
        );
    }
    for expected in [
        ModelTier::Refused,
        ModelTier::PassThrough,
        ModelTier::Bm25,
        ModelTier::Trigram,
        ModelTier::Fuzzy,
        ModelTier::FallbackHeadTail,
    ] {
        assert!(
            reached_tiers.contains(&expected),
            "filter tier {expected:?} unreachable"
        );
    }
    assert!(
        visited.len() > 20_000 && transitions > 20_000,
        "unexpectedly small state space: {} states, {} transitions",
        visited.len(),
        transitions
    );
}

#[test]
fn bisimulation_production_artifact_routing_matches_tla_model() {
    let workspace = tempfile::tempdir().unwrap();
    let sample_text = "alpha needle token\nbeta line\n";
    let meta = crate::tools::tool_output_artifact("bash", sample_text, 0);
    let valid_uri = meta.artifact_uri.clone();
    let bad_digest_uri = format!("aster://tool-output/bash/{}", "a".repeat(60));
    let invalid_tool_uri = "aster://tool-output/bad tool";

    for (uri_class, path) in [
        (UriClass::All, "aster://tool-output"),
        (UriClass::ByToolValid, "aster://tool-output/bash"),
        (UriClass::ByToolInvalid, invalid_tool_uri),
        (UriClass::SingleValid, valid_uri.as_str()),
        (UriClass::SingleBadDigest, bad_digest_uri.as_str()),
    ] {
        // Verify URI classification matches model
        let parsed = parse_artifact_target(path);
        match uri_class {
            UriClass::All | UriClass::ByToolValid | UriClass::SingleValid => {
                assert!(
                    parsed.is_ok(),
                    "expected valid for {uri_class:?}: {parsed:?}"
                );
            }
            UriClass::ByToolInvalid | UriClass::SingleBadDigest => {
                assert!(parsed.is_err(), "expected err for {uri_class:?}");
            }
        }

        for store_present in [false, true] {
            for retained in [false, true] {
                let mut ctx = ToolContext::new(workspace.path().to_path_buf());
                if store_present {
                    let store = ArtifactStore::new();
                    if retained {
                        store
                            .put_content_addressed(ToolArtifact {
                                artifact_id: meta.artifact_id.clone(),
                                artifact_uri: valid_uri.clone(),
                                tool_name: "bash".to_string(),
                                content: sample_text.to_string(),
                                original_bytes: sample_text.len(),
                                shown_bytes: 0,
                            })
                            .unwrap();
                    }
                    ctx = ctx.with_artifact_store(store);
                }

                for op in [Op::Read, Op::SearchGrep, Op::SearchBm25] {
                    // Expected terminal phase from TLA+ model
                    let expected = if matches!(
                        uri_class,
                        UriClass::SingleBadDigest | UriClass::ByToolInvalid
                    ) {
                        RoutePhase::RefusedFormat
                    } else if op == Op::Read && uri_class != UriClass::SingleValid {
                        RoutePhase::RefusedScope
                    } else if !store_present {
                        RoutePhase::RefusedStore
                    } else if retained {
                        RoutePhase::Content
                    } else if uri_class == UriClass::SingleValid {
                        RoutePhase::Missing
                    } else {
                        RoutePhase::EmptyScope
                    };

                    let out = match op {
                        Op::Read => read_page(&ctx, path, 0, 50, 0),
                        Op::SearchGrep => grep(
                            &ctx,
                            path,
                            "needle",
                            false,
                            0,
                            GrepOutputMode::Content,
                            PageRequest::parse(&serde_json::json!({}), 50, 100).unwrap(),
                        ),
                        Op::SearchBm25 => bm25_search(&ctx, path, "needle", Some(5), Some(2)),
                        Op::SearchUnsupported => unreachable!(),
                    };

                    match expected {
                        RoutePhase::Content => {
                            assert!(out.success, "{op:?} {uri_class:?}: {}", out.content);
                            assert!(
                                out.content.contains("needle"),
                                "{op:?} {uri_class:?}: {}",
                                out.content
                            );
                        }
                        RoutePhase::EmptyScope => {
                            assert!(out.success, "{op:?} {uri_class:?}: {}", out.content);
                        }
                        RoutePhase::Missing => {
                            assert!(!out.success);
                            assert!(
                                out.content.contains("not retained in this session"),
                                "{}",
                                out.content
                            );
                        }
                        RoutePhase::RefusedFormat => {
                            assert!(!out.success);
                            assert!(
                                out.content.contains("Invalid tool output"),
                                "{}",
                                out.content
                            );
                        }
                        RoutePhase::RefusedScope => {
                            assert!(!out.success);
                            assert!(
                                out.content.contains("multi-artifact scope"),
                                "{}",
                                out.content
                            );
                        }
                        RoutePhase::RefusedStore => {
                            assert!(!out.success);
                            assert!(
                                out.content.contains("outside the local artifact store"),
                                "{}",
                                out.content
                            );
                        }
                        _ => unreachable!(),
                    }
                }
            }
        }
    }
}

#[test]
fn bisimulation_production_intent_filter_cascade_matches_tla_model() {
    let padding = "routine step ok padding line value\n".repeat(200);
    let oversized_body =
        format!("{padding}\n## Details\nuseEffectHook qxmkpz_marker alpha_beta_gamma\n{padding}");
    let small_body = "short ok output\n";
    let uri = format!("aster://tool-output/bash/{}", "d".repeat(64));

    let cases = [
        (false, small_body, "alpha", IntentMatchTier::PassThrough),
        (true, &oversized_body, "alpha beta", IntentMatchTier::Bm25),
        (true, &oversized_body, "ffectHoo", IntentMatchTier::Trigram),
        (true, &oversized_body, "qxkmpz", IntentMatchTier::Fuzzy),
        (
            true,
            &oversized_body,
            "zzzz_unmatched_qqqq",
            IntentMatchTier::FallbackHeadTail,
        ),
    ];

    for (oversized, content, intent, expected_tier) in cases {
        assert!(validate_intent(&serde_json::json!({"intent": intent})).is_ok());
        for budget in [512usize, 1_024, 4_096] {
            let out = filter_output_by_intent(content, intent, budget, Some(&uri));
            assert_eq!(out.tier, expected_tier, "intent={intent} budget={budget}");
            assert_eq!(out.was_filtered, oversized);
            assert!(out.content.len() <= budget);
            assert!(!out.content.is_empty());
            if oversized {
                assert!(out.content.contains(&uri));
            }
        }
    }
}

/// Exact state of `specs/tla/ArtifactChunkCacheCoherence.tla` for
/// Uris = {0, 1, 2}, Versions = {1, 2} (0 = absent), MaxCache = 2.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
struct CacheCoherenceState {
    store: [u8; 3],
    cache: [u8; 3],
    pinned_mask: u8,
    last_query_uri: Option<u8>,
    last_cached_ver: u8,
    last_cold_ver: u8,
}

impl CacheCoherenceState {
    fn check_invariants(&self) {
        let cached_count = self.cache.iter().filter(|&&v| v != 0).count();
        // InvCacheBounded
        assert!(cached_count <= 2, "InvCacheBounded violated: {self:?}");
        for idx in 0..3 {
            if self.cache[idx] != 0 {
                // InvCacheSubsetOfStore
                assert_ne!(
                    self.store[idx], 0,
                    "InvCacheSubsetOfStore violated at {idx}: {self:?}"
                );
                // InvCacheHashMatchesStore
                assert_eq!(
                    self.cache[idx], self.store[idx],
                    "InvCacheHashMatchesStore violated at {idx}: {self:?}"
                );
            }
        }
        // InvCacheColdRefinement
        if self.last_query_uri.is_some() {
            assert_eq!(
                self.last_cached_ver, self.last_cold_ver,
                "InvCacheColdRefinement violated: {self:?}"
            );
        }
    }

    fn successors(&self) -> Vec<Self> {
        let mut out = Vec::new();
        // Put(u, v)
        for u in 0..3 {
            for v in 1..=2 {
                let mut next = *self;
                next.store[u] = v;
                next.cache[u] = 0;
                out.push(next);
            }
        }
        // Evict(u)
        for u in 0..3 {
            if self.store[u] != 0 && (self.pinned_mask & (1 << u)) == 0 {
                let mut next = *self;
                next.store[u] = 0;
                next.cache[u] = 0;
                out.push(next);
            }
        }
        // GcUnreferenced
        {
            let mut next = *self;
            for u in 0..3 {
                if (self.pinned_mask & (1 << u)) == 0 {
                    next.store[u] = 0;
                    next.cache[u] = 0;
                }
            }
            out.push(next);
        }
        // Lookup(u)
        for u in 0..3 {
            let cold = self.store[u];
            if cold == 0 {
                continue;
            }
            if self.cache[u] == cold {
                let mut next = *self;
                next.last_query_uri = Some(u as u8);
                next.last_cold_ver = cold;
                next.last_cached_ver = cold;
                out.push(next);
            } else {
                let cached_count = self.cache.iter().filter(|&&v| v != 0).count();
                if cached_count < 2 {
                    let mut next = *self;
                    next.cache[u] = cold;
                    next.last_query_uri = Some(u as u8);
                    next.last_cold_ver = cold;
                    next.last_cached_ver = cold;
                    out.push(next);
                } else {
                    for victim in 0..3 {
                        if self.cache[victim] != 0 {
                            let mut next = *self;
                            next.cache[victim] = 0;
                            next.cache[u] = cold;
                            next.last_query_uri = Some(u as u8);
                            next.last_cold_ver = cold;
                            next.last_cached_ver = cold;
                            out.push(next);
                        }
                    }
                }
            }
        }
        out
    }
}

#[test]
fn exhaustive_bfs_verifies_artifact_chunk_cache_coherence_tla_model() {
    let mut visited = HashSet::new();
    let mut queue = VecDeque::new();
    for pinned_mask in 0u8..8 {
        let init = CacheCoherenceState {
            store: [0; 3],
            cache: [0; 3],
            pinned_mask,
            last_query_uri: None,
            last_cached_ver: 0,
            last_cold_ver: 0,
        };
        if visited.insert(init) {
            queue.push_back(init);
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

    assert!(visited.len() > 1_000, "visited={}", visited.len());
    assert!(transitions > 10_000, "transitions={transitions}");
}

#[test]
fn bisimulation_production_artifact_chunk_cache_matches_cold_search() {
    use crate::tools::artifacts::MAX_CACHED_ARTIFACT_CHUNKS;

    let store = ArtifactStore::new();
    let ctx = ToolContext::new(std::env::temp_dir()).with_artifact_store(store.clone());

    let uri_a = format!("aster://tool-output/bash/{}", "a".repeat(64));
    let body_v1 = format!(
        "# Report\n{}\n## Alpha\nunique_version_one_marker\n",
        "filler line alpha\n".repeat(120)
    );
    let body_v2 = format!(
        "# Report\n{}\n## Beta\nunique_version_two_marker\n",
        "filler line beta\n".repeat(120)
    );

    store.put(ToolArtifact {
        artifact_id: "tool-output:bash:a".into(),
        artifact_uri: uri_a.clone(),
        tool_name: "bash".into(),
        content: body_v1.clone(),
        original_bytes: body_v1.len(),
        shown_bytes: 0,
    });

    // Cold search populates cache, warm search hits cache with identical output.
    let cold_v1 = bm25_search(&ctx, &uri_a, "unique_version_one_marker", Some(3), Some(2));
    assert!(cold_v1.success);
    assert_eq!(cold_v1.metadata.as_ref().unwrap()["cache_hits"], 0);
    assert_eq!(store.chunk_cache_len(), 1);

    let warm_v1 = bm25_search(&ctx, &uri_a, "unique_version_one_marker", Some(3), Some(2));
    assert_eq!(warm_v1.content, cold_v1.content);
    assert_eq!(warm_v1.metadata.as_ref().unwrap()["cache_hits"], 1);

    // Overwriting the URI via mutable `put` must invalidate stale chunks immediately.
    store.put(ToolArtifact {
        artifact_id: "tool-output:bash:a".into(),
        artifact_uri: uri_a.clone(),
        tool_name: "bash".into(),
        content: body_v2.clone(),
        original_bytes: body_v2.len(),
        shown_bytes: 0,
    });
    assert_eq!(store.chunk_cache_len(), 0);
    let stale_check = bm25_search(&ctx, &uri_a, "unique_version_one_marker", Some(3), Some(2));
    assert!(!stale_check.content.contains("unique_version_one_marker"));
    let fresh_v2 = bm25_search(&ctx, &uri_a, "unique_version_two_marker", Some(3), Some(2));
    assert!(fresh_v2.content.contains("unique_version_two_marker"));

    // GC invalidates unpinned cache entries cleanly.
    assert_eq!(store.gc_unreferenced(), 1);
    assert_eq!(store.chunk_cache_len(), 0);

    // Inserting & searching more than MAX_CACHED_ARTIFACT_CHUNKS strictly respects the ceiling.
    for idx in 0..(MAX_CACHED_ARTIFACT_CHUNKS + 12) {
        let hex = format!("{idx:064x}");
        let uri = format!("aster://tool-output/bash/{hex}");
        let content = format!("# Item {idx}\nmarker_item_{idx:03}\n");
        store.put(ToolArtifact {
            artifact_id: format!("tool-output:bash:{hex}"),
            artifact_uri: uri.clone(),
            tool_name: "bash".into(),
            content: content.clone(),
            original_bytes: content.len(),
            shown_bytes: 0,
        });
        let hit = bm25_search(
            &ctx,
            &uri,
            &format!("marker_item_{idx:03}"),
            Some(2),
            Some(1),
        );
        assert!(hit.success);
        assert!(hit.content.contains(&format!("marker_item_{idx:03}")));
        assert!(
            store.chunk_cache_len() <= MAX_CACHED_ARTIFACT_CHUNKS,
            "cache exceeded bound: {} > {}",
            store.chunk_cache_len(),
            MAX_CACHED_ARTIFACT_CHUNKS
        );
    }
    assert_eq!(store.chunk_cache_len(), MAX_CACHED_ARTIFACT_CHUNKS);
}
