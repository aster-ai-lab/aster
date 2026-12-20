# Evidence: Context-Mode Enhancements (Intent-Driven Artifact BM25 Filtering, Bounded Chunk Cache, Zero-LLM Deterministic PreCompact Snapshots, ACL/ACP Wiring & Prompt Guidance)

- **Date**: 2026-12-20
- **Host**: macOS (`arm64`), pinned workspace Rust toolchain (`rustc 1.97.1 (8bab26f4f 2026-07-14)`, `cargo 1.97.1 (c980f4866 2026-06-30)`, `cargo --locked`), `Z3 5.3.3`
- **Target Crates**: `aster-core 9.4.16`, `aster-acp 9.4.16`

## Scope & Implemented Changes

1. **Feature 1 — Intent-Driven Instant BM25 Filtering, Unified Artifact Search & Bounded Content-Addressed Chunk Cache**
   - Added [intent_filter.rs](../../../../crates/code/core/src/tools/intent_filter.rs) (with sibling [intent_filter_tests.rs](../../../../crates/code/core/src/tools/intent_filter_tests.rs) and [intent_filter_formal_verification.rs](../../../../crates/code/core/src/tools/intent_filter_formal_verification.rs)):
     - Closed `IntentMatchTier` (`PassThrough`, `Bm25`, `Trigram`, `Fuzzy`, `FallbackHeadTail`) with `parse()` / `as_str()`.
     - Fail-closed `validate_intent` entry-boundary validation (trimmed non-empty, `<= 512` bytes).
     - Markdown heading and fence-preserving chunking (`MAX_FENCE_CHUNK_BYTES = 12_288`, `MAX_CHUNKS_PER_ARTIFACT = 256`).
     - Deterministic 3-tier cascade (`PortableLexicalIndex` BM25 with explicit `doc_to_chunk` index mapping → lowercase trigram/substring overlap → bounded `search_fallback::find_fuzzy` → `FallbackHeadTail`) with strict UTF-8 byte-budget conservation (`effective_budget = budget_bytes.max(512)`).
   - Extended [artifact_view.rs](../../../../crates/code/core/src/tools/artifact_view.rs) and [search.rs](../../../../crates/code/core/src/tools/builtin/search.rs):
     - Added `ArtifactTarget::{All, ByTool, Single}` covering `aster://tool-output`, `aster://tool-output/<tool>`, and `aster://tool-output/<tool>/<64-hex>` while preserving Issue #388 SHA-256 64-hex fail-closed errors.
     - Added `bm25` and multi-artifact `grep` queries over retained session artifacts; refused `read_page` on multi-artifact scopes and refused `glob`/`semantic`/`hybrid` on artifact paths fail-closed.
   - Added a bounded (`MAX_CACHED_ARTIFACT_CHUNKS = 64`), SHA-256-verified, FIFO-evicted in-memory artifact chunk cache in [artifacts.rs](../../../../crates/code/core/src/tools/artifacts.rs) (`ArtifactStore::chunks_for_artifact`), parsed outside the store lock and invalidated deterministically on `put` overwrite, `gc_unreferenced`, and `enforce_limits`, and wired into `artifact_view::bm25_search` (reporting `cache_hits` in metadata).
   - Wired optional `intent` parameter into [bash.rs](../../../../crates/code/core/src/tools/builtin/bash.rs) and [web_fetch.rs](../../../../crates/code/core/src/tools/builtin/web_fetch.rs), plus [tools/mod.rs](../../../../crates/code/core/src/tools/mod.rs), [tools/builtin/mod.rs](../../../../crates/code/core/src/tools/builtin/mod.rs), [tools/builtin/search_fallback.rs](../../../../crates/code/core/src/tools/builtin/search_fallback.rs), and [tools/builtin/web_fetch/tests.rs](../../../../crates/code/core/src/tools/builtin/web_fetch/tests.rs).

2. **Feature 2 — Zero-LLM Deterministic `PreCompact` Structured State Snapshots**
   - Added [snapshot.rs](../../../../crates/code/core/src/compaction/snapshot.rs) (with sibling [snapshot_tests.rs](../../../../crates/code/core/src/compaction/snapshot_tests.rs) and [snapshot_formal_verification.rs](../../../../crates/code/core/src/compaction/snapshot_formal_verification.rs)):
     - Closed `CompactionModeV1` (`Llm` default, `DeterministicSnapshot`) with `parse()`, `as_str()`, `is_default()`, and fail-closed `validate_call_overrides()`.
     - Invariant-bearing `DeterministicSnapshotBudget` (private `max_bytes`, default `2_048`, admitted range `[256, 32_768]`, fallible constructor).
     - Single-source-of-truth 4-layer precedence resolver `resolve_compaction_settings` (`explicit > persisted > acl > builtin_default`).
     - Mechanical typed extraction (`extract_session_events_from_messages` / `extract_session_events_from_folded`) reading only typed `ToolUse`/`ToolResult` payloads, tracking mechanical error resolution by `(tool_name, target_key)` and validated SHA-256 `aster://tool-output/...` URIs (Constitution XIV/XV compliant).
     - Monotonic 6-tier priority renderer (`Focus` → `UnresolvedErrors` → `ModifiedFiles` → `Commands` → `RetainedArtifacts` → `InspectedFiles`) with strict `body.len() <= max_bytes` UTF-8 conservation.
   - Wired zero-LLM `compact_messages_deterministic`, `deterministic_folded_handoff`, and `AgentSession::compact_conversation_with_options` across [compaction.rs](../../../../crates/code/core/src/compaction.rs), [lib.rs](../../../../crates/code/core/src/lib.rs), [agent.rs](../../../../crates/code/core/src/agent.rs), [agent/loop_builder.rs](../../../../crates/code/core/src/agent/loop_builder.rs), [agent/llm_turn.rs](../../../../crates/code/core/src/agent/llm_turn.rs), [store/session_data.rs](../../../../crates/code/core/src/store/session_data.rs), [store/tests.rs](../../../../crates/code/core/src/store/tests.rs), [agent_api.rs](../../../../crates/code/core/src/agent_api.rs), [agent_api/session_options.rs](../../../../crates/code/core/src/agent_api/session_options.rs), [agent_api/session_config.rs](../../../../crates/code/core/src/agent_api/session_config.rs), [agent_api/session_builder.rs](../../../../crates/code/core/src/agent_api/session_builder.rs), [agent_api/session_persistence.rs](../../../../crates/code/core/src/agent_api/session_persistence.rs), [agent_api/session_compact.rs](../../../../crates/code/core/src/agent_api/session_compact.rs), and [fact_control/compaction.rs](../../../../crates/code/core/src/fact_control/compaction.rs).
   - Preserved default persisted JSON wire layout via `#[serde(default, skip_serializing_if = "...")]` on `SessionConfig`.

3. **ACL Configuration, ACP Wiring & System Prompt Guidance**
   - Added `CompactionConfig` (`compaction { mode, deterministic_snapshot_max_bytes }`) to [config/mod.rs](../../../../crates/code/core/src/config/mod.rs), strict closed-set ACL block parsing in [config/loader.rs](../../../../crates/code/core/src/config/loader.rs), and closed-set tests in [config/tests.rs](../../../../crates/code/core/src/config/tests.rs).
   - Propagated ACL `compaction` defaults in [session_open.rs](../../../../crates/code/acp/src/agent/session_open.rs) (`with_compaction_config_defaults`, preserving `Explicit > Persisted > ACL > Built-in`) and wired optional fail-closed `"mode"` + `"snapshotMaxBytes"` / `"snapshot_max_bytes"` overrides on `aster/compact_conversation` in [extensions.rs](../../../../crates/code/acp/src/agent/extensions.rs), with ACP unit & end-to-end tests in [session_setup_tests.rs](../../../../crates/code/acp/src/agent/session_setup_tests.rs).
   - Updated [repository_tool_contract.md](../../../../crates/code/core/prompts/common/repository_tool_contract.md) and [repository_tool_contract_readonly.md](../../../../crates/code/core/prompts/common/repository_tool_contract_readonly.md) with concise guidance to pass `intent` on large `bash`/`web_fetch` calls and query `aster://tool-output` via `search(mode="bm25"|"grep")`.

4. **End-to-End Integration Suites**
   - [context_mode_e2e.rs](../../../../crates/code/core/tests/context_mode_e2e.rs) (6 scenarios):
     1. Real `bash` execution (> 30 KB) with BM25 intent filtering, single/tool/session-wide artifact BM25 search, exact line `read` recovery, and fail-closed invalid intent checks.
     2. Real `WebFetchTool` execution through an in-process loopback HTTP proxy (> 20 KB HTML → Markdown conversion, BM25 intent filtering, `ArtifactStore` retention, cold-vs-warm chunk cache hit byte-for-byte identity, session-wide BM25 search, and `read` recovery with 0 second HTTP fetch).
     3. Real `Agent` + `FileSessionStore` deterministic zero-LLM manual compaction with obligation sealing, `CompactionSource` recovery via both `grep` and `bm25`, fresh `Agent` reload + bare-options resume inheritance, and post-resume zero-LLM compaction.
     4. Real `Agent` zero-LLM deterministic auto-compaction triggered under context pressure (`AutoCompact { phase: "completed" }`, 0 LLM compaction calls).
     5. Real ACL `compaction { ... }` → `Agent::from_config` inheritance, `Explicit(Llm) > ACL(DeterministicSnapshot)` override, `Persisted > ACL` resume preservation, and per-call `compact_conversation_with_options` override + fail-closed cross-field refusal.
     6. Fail-closed validation of out-of-range `deterministic_snapshot_max_bytes` session options.
   - [session_setup_tests.rs](../../../../crates/code/acp/src/agent/session_setup_tests.rs) (3 new ACP scenarios): ACL compaction propagation into `session_options_for`, fail-closed `parse_compact_request_overrides`, and real ACP `prompt()` → `aster/compact_conversation { mode: "deterministic_snapshot", snapshotMaxBytes: 1024 }` with 0 LLM compaction requests.

## Adversarial Findings Caught & Resolved

1. **BM25 zero-token chunk index shift** (caught by production bisimulation): `PortableLexicalIndex::build` drops empty/punctuation-only chunks, shifting subsequent ordinals. Fixed via explicit `doc_to_chunk: Vec<usize>` mapping + regression test `zero_token_punctuation_chunks_never_shift_bm25_chunk_indices`.
2. **Resume inheritance & precedence over ACL changes** (caught by adversarial review): added explicit/ACL provenance flags (`compaction_mode_explicit`, `compaction_from_acl`, `snapshot_budget_from_acl`) and single-source-of-truth `resolve_compaction_settings` so `Explicit > Persisted > ACL > Built-in` holds across new sessions, resume, and ACP `host_session_options`.
3. **Backtick-wrapped artifact URIs**: `extract_valid_artifact_uris` trims `` ` `` delimiters around Markdown-formatted `aster://tool-output/...` URIs.
4. **Clippy `collapsible_if` in `apply_acl_compaction_defaults`** (caught by Clippy sweep): collapsed nested `if` in `session_config.rs` so all new/modified code passes `cargo clippy --all-targets --no-deps` with 0 warnings.

## Verification Commands & Observed Results

| Check | Command | Observed Result |
| --- | --- | --- |
| Workspace format | `cargo fmt --all -- --check` | Pass (exit 0) |
| Core & ACP format | `cargo fmt -p aster-core -p aster-acp -- --check` | Pass (exit 0) |
| Diff hygiene (31 modified files) | `git diff --check -- <touched paths>` | Pass (exit 0) |
| Z3 unbounded SMT proofs | `/opt/homebrew/bin/z3 docs/formal/context_mode_proofs.smt2` | Pass (exit 0; 7/7 proofs `unsat`) |
| Exhaustive BFS + production bisimulation | `cargo test --locked -p aster-core --lib -- tools::intent_filter::formal_verification:: compaction::snapshot::formal_verification::` | 8 passed, 0 failed, 0 ignored |
| Focused `aster-core` unit suite | `cargo test --locked -p aster-core --lib -- tools::intent_filter:: tools::artifact_view:: tools::artifacts:: tools::builtin::bash:: tools::builtin::web_fetch:: tools::builtin::search tools::builtin::bm25:: compaction:: config::tests:: config::loader_tests:: prompts::tests:: fact_control::compaction_budget_tests:: agent_api::tests::compact:: agent_api::session_config:: agent_api::session_persistence:: store::tests::` | 530 passed, 0 failed, 6 ignored |
| Final post-clippy-fix Core check | `cargo test --locked -p aster-core --lib -- tools::intent_filter::formal_verification:: compaction::snapshot::formal_verification:: agent_api::session_config:: agent_api::session_persistence::` | 43 passed, 0 failed, 0 ignored |
| Core E2E integration suite | `cargo test --locked -p aster-core --test context_mode_e2e` | 6 passed, 0 failed, 0 ignored |
| Persisted schema roundtrip | `cargo test --locked -p aster-core --test test_persisted_schema_roundtrip` | 11 passed, 0 failed, 0 ignored |
| ACP targeted unit & E2E suite | `RUST_MIN_STACK=8388608 cargo test --locked -p aster-acp --lib -- agent::session_setup_tests:: agent::plan_replay_tests:: agent::prompt_boundary_tests:: agent::host_methods_tests:: agent::commands::tests::` | 34 passed, 0 failed, 2 ignored (live LLM) |
| Core + ACP Clippy (`--all-targets`) | `cargo clippy --locked -p aster-core -p aster-acp --all-targets --no-deps` | Pass (exit 0); 0 warnings in new or modified hunks |

## Pre-Existing Unrelated Failures Observed Separately

- `crates/code/core/tests/crate_root_surface.rs`: `visible` count passed (`<= 150`; Phase 2 added 0 new crate-root exports), while pre-existing ratchet checks failed on `HIDDEN_BASELINE` (`399` vs `644`) and `PUB_MOD_BASELINE` (`77` vs `81`).
- `crates/code/core/tests/session_checkpoint_v1.rs`: 11/12 passed; `semantic_and_logical_state_form_one_exact_portable_checkpoint` failed on a pre-existing serialized size delta (`2169` vs `2090` bytes, unrelated because new `SessionConfig` fields use `skip_serializing_if` and add 0 bytes for defaults).
- `cargo check --locked -p aster --bin aster`: failed in `aster-tools-api/build.rs` because `protoc` is not installed on this host (`apps/aster` and `crates/terminal` were not modified).

## Formal Artifacts

- [ArtifactIntentFilterAndSearch.tla](../../../../specs/tla/ArtifactIntentFilterAndSearch.tla) & [ArtifactIntentFilterAndSearch.cfg](../../../../specs/tla/ArtifactIntentFilterAndSearch.cfg) ↔ [intent_filter_formal_verification.rs](../../../../crates/code/core/src/tools/intent_filter_formal_verification.rs) (9 safety invariants + routing & cascade bisimulation)
- [ArtifactChunkCacheCoherence.tla](../../../../specs/tla/ArtifactChunkCacheCoherence.tla) & [ArtifactChunkCacheCoherence.cfg](../../../../specs/tla/ArtifactChunkCacheCoherence.cfg) ↔ [intent_filter_formal_verification.rs](../../../../crates/code/core/src/tools/intent_filter_formal_verification.rs) (4 safety invariants + cold-vs-cached production bisimulation)
- [DeterministicPreCompactSnapshot.tla](../../../../specs/tla/DeterministicPreCompactSnapshot.tla) & [DeterministicPreCompactSnapshot.cfg](../../../../specs/tla/DeterministicPreCompactSnapshot.cfg) ↔ [snapshot_formal_verification.rs](../../../../crates/code/core/src/compaction/snapshot_formal_verification.rs) (6 safety invariants + snapshot bisimulation)
- [CompactionConfigPrecedence.tla](../../../../specs/tla/CompactionConfigPrecedence.tla) & [CompactionConfigPrecedence.cfg](../../../../specs/tla/CompactionConfigPrecedence.cfg) ↔ [snapshot_formal_verification.rs](../../../../crates/code/core/src/compaction/snapshot_formal_verification.rs) (4 safety invariants + 8,748-state exhaustive production bisimulation)
- [context_mode_proofs.smt2](../../../../docs/formal/context_mode_proofs.smt2) (7 unbounded `Int`/`Bool` Z3 SMT-LIB2 proofs)

## Explicitly Not Claimed

- **No JVM TLC runtime execution on this host**: `/usr/bin/java` reports no installed Java Runtime, so `tla2tools.jar` was not executed directly; all 4 TLA+ models' finite-state safety invariants are exhaustively verified via matching Rust BFS model checkers cross-checked against production evaluators, and unbounded integer/conservation properties are proved with Z3 5.3.3.
- **macOS `arm64` host only**: Linux and Windows runtime behavior were not natively executed on this host.
- **`apps/aster` CLI binary build & `apps/studio` UI not modified/executed**: `apps/aster` compilation is blocked on this host by missing `protoc` for `crates/terminal/crates/codegen/aster-tools-api`; `apps/studio` is a separate private submodule outside this change.
- **No live external LLM or public internet calls**: E2E, `web_fetch`, and ACP tests used hermetic local mock servers / loopback HTTP proxy.
- **Timed-out `bash` diagnostics**: timed-out `bash` commands intentionally retain timeout diagnostics via standard artifact truncation rather than intent filtering so timeout failures are never hidden.
- **No git branch, worktree, commit, or release action**: all changes remain directly on the current checkout with pre-existing unrelated dirty changes preserved.
