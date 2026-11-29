# Aster TUI Long-Horizon `/goal` Stability Evaluation & `klang` Continuation (`kimi-01/k3.1-pro`)

- **Date**: 2026-11-29
- **Host**: macOS (`aarch64-apple-darwin`), `rustc 1.97.1` (workspace toolchain), `python3 3.9` (system), `clang 21.0.0`, `ctest` (Homebrew CMake 4.x)
- **Model & Config**: `kimi-01/k3.1-pro` (`reasoning_effort = "max"`) loaded via `ASTER_CONFIG=/Volumes/GXF-Q-8T/config.acl`
  - `config.acl` SHA-256 before & after all runs: `2323b9e852b3669ce7cf1bc93fd8f1195b8255a464e39ba015b526fa89578d8a` (unchanged; zero credentials logged or stored)
- **Evaluated Workspace**: `/Volumes/GXF-Q-8T/kense/klang` (`HEAD dc026651fbf1c0e15827c4a3ede4527fd9a554e5`, all 29 pre-existing modified tracked files + 6 untracked files preserved untouched; no `git commit` performed)
- **Aster Workspace Base**: `/Volumes/GXF-Q-8T/aster` (`HEAD 40659a8451fc4d1c4a805ea0d1b134ff843bdd1d`, "Render goal setup progress in the terminal status row"; all pre-existing unrelated dirty entries preserved untouched)

---

## 1. Paired Binary Identities

| Stage | `--build-id` | `target/debug/aster` SHA-256 | `target/debug/aster-acp` SHA-256 |
|---|---|---|---|
| **Before (HEAD `40659a845`)** | `aster-cli-pair-v1:c2b98638ef39d0a38acc48bac99be6f4893b2450:aarch64-apple-darwin` | `87941780797b8155b5590e12de13a20ae452ee3fa47a88c3ea4e99ca8dce6346` | `0827bcb72bfc976b19eebd1639c3013966d275ec8df411530c8ff9e8afc07771` |
| **After P0 (Phase 2)** | `aster-cli-pair-v1:31829be64899213f9302aef504e1e32e869e89d3:aarch64-apple-darwin` | `e4b4899a4a47640bf07e50954131e1bd55e89b415cb82e135048afe892f3da50` | `93e04a512c865ef3d5b100fcf4ef3782b0bfceb33241822f041f442f33af59b4` |
| **After P0 + Verifier Verdict Refinement (Final, Phase 3C & Phase 4)** | `aster-cli-pair-v1:81b13289387682f3eb4ab39b55bb179edd56c7dc:aarch64-apple-darwin` | `e4be9c44801f8366790ff18c1d3f88ceb7ff743dc2b41292dad8e574c68b4dca` | `389926827b9058d010f9d4a0e118af73045b16ea43d32bf59e164188f086dac9` |

---

## 2. Live Real-PTY `aster tui` `/goal` Evaluation Matrix (Before vs After)

All live runs executed `aster` in a real `40x120` `xterm-256color` PTY (`--fullscreen --trust --no-plan --yolo --model kimi-01/k3.1-pro`) with an `ASTER_ACP_AGENT_BIN` wrapper recording sidecar PIDs/generations and live `.aster/sessions/.../*.jsonl` fact tracking.

| Run | Binary | Session ID | Duration | Planning (`Preparing the goal plan…`) | Stages Accepted / Planned | Slices Admitted / Settled | Tool Calls (`prepared`/`result`) | Slice KV Cache Hit Rates | TUI RSS (min/max/end MB) | ACP RSS (min/max/end MB) | Sidecar Gens / Anomalies / Exit RC | Key Behavioral Result |
|---|---|---|---:|---:|---:|---:|---:|---|---:|---:|---:|---|
| **Phase 1 (Before P0)** | `c2b98638ef39` | `51a9dc31-6903-4cdc-a9bf-c36648b4c80f` | `1770.8s` | `333.4s` (`2,380` frames) | **`0 / 4` (DEADLOCK)** | `3 / 2` | `68 / 68` | `90.89%`, `89.79%` | `120.3 / 140.8 / 121.6` | `129.3 / 1384.8 / 433.8` | `1 / 0 / 0` | Fixed `bench_run.k` in Slice 1 & independent verifier returned `Passed`, yet `stage_1` rejected twice (`0/4` deadlock). Tested live `Ctrl+C` subagent cancel modal, `/goal pause` (`seq=186`), `/quit`. |
| **Phase 1 Resume Check** | `31829be64899` | `51a9dc31-6903-4cdc-a9bf-c36648b4c80f` | `26.1s` | n/a | `0 / 4` (Paused) | replayed 186 facts | n/a | n/a | `120.1` | `134.2` | `1 / 0 / 0` | Cold-restart `--resume` + `/goal status` cleanly restored `目标已暂停` with zero reconcile lock. |
| **Phase 2 (After P0)** | `31829be64899` | `355c13e6-dc78-4f88-8647-499ee4333605` | `2701.0s` | `221.9s` (`1,584` frames) | **`2 / 3` (1st-slice accept on S1 & S2)** | `3 / 2` | `180 / 179` | **`92.59%`**, **`97.00%`** | `118.8 / 144.2 / 118.9` | `128.9 / 2380.0 / 1635.3` | `1 / 0 / 0` | `S1` (`fuzzgen.k`, 51 tools) accepted on 1st slice (`seq=137`); `S2` (`covscan.k`, 82 tools) accepted on 1st slice (`seq=356`); `S3` fixed `test/run_tests.py` & passed full suite (`seq=472`) before 2700s cap sent `/quit` mid-`ctest` (`seq=474`). |
| **Phase 2 Resume Check** | `31829be64899` | `355c13e6-dc78-4f88-8647-499ee4333605` | `90.4s` | n/a | `2 / 3` (Reconcile) | replayed 474 facts | `180 / 179` | n/a | `120.8 / 136.2` | `112.2 / 779.6` | `1 / 0 / 0` | Cold-restart `--resume` + `/goal status` & `/goal resume` failed closed (`目标尚未完成 已完成 2/3 项。 需要核对执行记录后继续。`) due to unsettled `seq=474` `tool.prepared`. |
| **Phase 3A & 3B (Diagnostic)** | `d369e75d48d1` / `31355cee548d` | `4408571a-...` / `bb4ffe81-...` | `939.8s` / `531.2s` | `191.9s` / `136.5s` | `0 / 3` (caught verdict gaps) | `3 / 3` | `29 / 29` / `24 / 24` | — | `136.6` / `139.3` | `759.4` / `719.1` | `1 / 0 / 0` | Live runs uncovered two structured verifier schema gaps on pure read-only stages (`{"verdict": "PASS"}` matching `prompts/agents/verification.md`, and `{"status": "Passed", "verdict": "<Chinese prose summary>"}`); both fixed fail-closed before Phase 3C. |
| **Phase 3C (Final Binary)** | `81b132893876` | `36eb7ad3-bbe6-4e30-96cd-efe36d8c6a8c` | `1801.0s` | `152.6s` (`1,012` frames) | **`2 / 3` (S1 1st-slice + S2 fail-closed retry -> accept)** | `4 / 3` | `28 / 28` | `89.93%`, `88.53%`, `86.45%` | `111.5 / 139.7 / 117.3` | `129.3 / 908.9 / 177.4` | `1 / 0 / 0` | `S1` (pure read-only) accepted on 1st slice (`seq=39`); `S2` hit new `cmake-default` preset (`seq=49`), respected subagent `Failed` (`seq=61`) fail-closed, then passed retry (`seq=94`); `S3` verifier returned `verdict=PASS`/`status=Passed` right before 1800s cap. |
| **Phase 3C Resume Check** | `81b132893876` | `36eb7ad3-bbe6-4e30-96cd-efe36d8c6a8c` | `51.5s` | n/a | `2 / 3` (Reconcile) | replayed 113 facts | `28 / 28` | n/a | `120.5 / 137.4` | `134.8 / 770.6` | `1 / 0 / 0` | Proved P1 finding: `/quit` during active LLM turn (even with `tool.prepared == tool.result == 28`) leaves open `aster.goal.slice.admitted` (`seq=96`) and strands `--resume` in `Reconcile`. |
| **Phase 4 (Terminal Proof)** | `81b132893876` | `ee112c28-b61c-4d93-9a6d-aeb012c0e12e` | `365.8s` | `81.3s` (`486` frames) | **`1 / 1` (`aster.goal.completed`)** | `1 / 1` | `4 / 4` | `75.62%` | `128.0 / 139.9 / 139.9` | `128.8 / 772.5 / 772.5` | `1 / 0 / 0` | End-to-end terminal completion on 1st slice: `seq=21` verifier `Passed` -> `seq=24` `aster.goal.step.accepted` (`closes_goal`) -> `seq=25` `aster.goal.slice.settled` -> **`seq=26` `aster.goal.completed`** -> UI **`目标已完成`** -> `/goal status` confirmed `目标已完成` -> `/quit` (`rc=0`). |

---

## 3. Root Causes Found & Fixed in `aster-core`

1. **P0-1: 64 KiB goal evidence cliff & duplicate metadata bloat** (`crates/code/core/src/fact_control/goal_evidence.rs`)
   - **Root cause**: `goal_tool_observation` serialized full `before`/`after` file copies on `edit`/`write`/`patch`, duplicated `bash` stdout under `metadata.output` and `metadata.shell_output_streams`, and kept `read` layout metadata and duplicate `task` excerpts. Any realistic multi-tool stage exceeded the hardcoded 64 KiB cliff (Phase 1 Slice 1 = 248 KiB, Slice 2 = 70 KiB) and silently returned `None` with the misleading `"Admissible settled receipts and fresh independent verification for this stage are not established..."` feedback.
   - **Fix**: Stripped redundant duplicate metadata copies in the judge-only projection without mutating original persisted receipts, and replaced the temporary cliff with `serialize_bounded_goal_evidence` (retaining all mandatory receipts — mutations, failures/non-zero exit, `task`, `verification_report` — plus the newest supporting receipts within 64 KiB and explicit `omitted_supporting_receipts` count + `tool_call_ids`, while still failing closed if any single receipt or the mandatory set alone exceeds 64 KiB).

2. **P0-2: Non-preset (CMake/CTest) & independent `verification` subagent acceptance deadlock** (`crates/code/core/src/verification.rs`, `crates/code/core/src/tools/task.rs`, `crates/code/core/src/tools/task/parallel_task.rs`, `crates/code/core/src/agent/tool_completion_runtime.rs`)
   - **Root cause**: `verification_presets_for_workspace` had no `CMakeLists.txt`/`ctest` preset, and `TaskTool`/`ParallelTaskTool` discarded native `verification` subagent verdicts without attaching `metadata["verification_report"]` (`verification_author: "verifier"`). Once a stage mutated files in Slice 1 and failed the 64 KiB gate, Slice 2+ had an empty `MutationLedger` (refusing `DiskContentAttestor`) and zero report producers — an unrecoverable deadlock; pure read-only verification stages faced the same block.
   - **Fix**:
     - Added `cmake-default` preset (`cmake:test` -> `ctest`) when `CMakeLists.txt` exists.
     - Added private `verifier_reports` tracking on `TaskExecutor` (zero public API changes) for synchronous, read-only, non-cancelled native `verification` subagents that actually executed tools (`child_tool_calls > 0`, `child_forced_stop.is_none()`).
     - Mapped closed-set structured `status`/`verdict` enum values (`Passed`/`PASS`, `Failed`/`FAIL`, `Blocked`/`NeedsReview`/`PARTIAL`, failing closed on unknown or disagreeing canonical tokens while allowing a canonical enum `status` paired with a free-text `verdict` summary) or child `verification_reports` into `metadata["verification_report"]` + `metadata["verification_author"] = "verifier"` only when `changed.is_empty()` and every task in the batch emitted a verifier report.
     - Bound `report.effect_digest` to `state.mutations.digest()` in `record_current_call_verification` for passing read-only `task` verifier calls when mutations are present in the current turn.

---

## 4. Observed Non-Blocking Stability Findings (Recorded Separately, Not Changed)

- **P1 — Active-turn `/quit` strands `--resume` in `GoalTickDecisionV1::Reconcile`**:
  - Graceful `Ctrl+C` writes `aster.goal.slice.settled` (verified in Phase 3A `seq=104`, Phase 3B `seq=98`) and `/goal pause` -> `/quit` -> `--resume` cleanly restores `目标已暂停` (Phase 1 Resume Check).
  - By contrast, issuing `/quit` during an active `/goal` turn exits immediately without settling the active slice — even when `tool.prepared == tool.result` (Phase 3C `28/28`) — and `/goal resume` never invokes `session.reconcile_goal_slices()` nor offers a TUI reconciliation path, leaving the session permanently in `需要核对执行记录后继续。`.
- **P2 — `aster-acp` RSS spikes (`1.38–2.38 GB`) correlated with `workspace::retrieval::runtime` partial-index retry loop**:
  - `aster-acp` logs recorded `632` repeated `WARN` entries in Phase 2 (`98` in Phase 1) at ~300 ms intervals: `workspace retrieval catalog is partially indexed ... third_party/cute_spirv/cute_spirv.h produced more than 128 chunks (TooManyChunks)`, alongside `60` `workspace persistent index update failed error=stale` warnings in Phase 1. Meanwhile `aster` TUI RSS stayed flat (`111–144 MB`, zero leak across 45 minutes).
- **P1/Info — Planning latency under `reasoning_effort = "max"`**:
  - `../config.acl` explicitly configures `reasoning_effort = "max"`. Goal pre-analysis planning took `81.3s–333.4s` across runs. HEAD `40659a845` animated `Preparing the goal plan…` cleanly in the terminal status row (`486–2,380` frames per run, zero scrollback pollution), and the streaming liveness watchdog kept every planning stream alive past the 120s/300s thresholds without false timeouts.
- **P2 — `mutation_delta` in `aster.goal.slice.settled`**:
  - `MutationLedger::turn_progress.effects_recorded` in `crates/code/core/src/harness_loop.rs` stayed `0` even on file-mutating slices (Phase 1 Slice 1, Phase 2 S1 & S2). Continuation progress functioned via workspace evidence, so this did not block acceptance.

---

## 5. `aster` Verification Commands & Actual Results

All checks executed from `/Volumes/GXF-Q-8T/aster` on the final tree (`81b132893876`):

1. `cargo fmt -p aster-core -- --check` -> **exit 0** (clean; `cargo fmt --all -- --check --files-with-diff` reports only pre-existing untouched submodule file `apps/studio/src-tauri/src/agent_plane/reasoning_transport_tests.rs`).
2. `git diff --check` -> **exit 0** (clean).
3. `cargo clippy --locked -p aster-core --all-targets --no-deps` -> **exit 0**; zero new warnings in any of the 8 touched files (1 pre-existing `clippy::too_many_arguments` warning on untouched `record_native_artifact_verification` at `crates/code/core/src/agent/tool_completion_runtime.rs:349`).
4. `cargo test --locked -p aster-core --lib -- goal_evidence goal_facade::tests::execution::acceptance goal_facade::tests::execution::evidence verification::tests tools::task::tests::claim_loan verification_metadata_tests` -> **93 passed, 0 failed, 0 ignored** (`1.04s`).
   - New hermetic tests included:
     - `fact_control::goal_evidence::tests::multi_receipt_stage_strips_duplicate_metadata_and_selects_bounded_sources_fail_closed`
     - `tools::task::tests::claim_loan::native_verifier_subagent_emits_fail_closed_verification_report` (5 cases: `status: "Passed"`, zero-tool refusal, `status: "Blocked"`, `verdict: "PASS"`, conflicting `status`+`verdict` refusal, `status: "Passed"` + prose `verdict` summary)
     - `verification::tests::shell_verification_report_attaches_for_cmake_ctest_preset`
5. Broader `cargo test --locked -p aster-core --lib -- goal_evidence goal_facade::tests::execution verification::tests tools::task::tests::claim_loan verification_metadata_tests` -> **199 passed, 1 failed** (pre-existing unrelated failure on `HEAD 40659a845`: `agent_api::goal_facade::tests::execution::settlement::a_stopped_owner_at_each_barrier_reconciles_without_replay_or_new_usage` at `settlement.rs:272`, because `receipts.rs:1709` excludes `ToolRecoveryPolicy::ReplaySafe` tools like `VerifySource` from `debt.unresolved`; none of `receipts.rs`, `turn_facts.rs`, or `settlement.rs` were modified).
6. `cargo test --locked -p aster-acp --test goal_resilience_e2e --test tui_913_hermetic` -> **`goal_resilience_e2e`: 4 passed, 0 failed** (`3.63s`); **`tui_913_hermetic`: 11 passed, 0 failed** (`6.42s`).
7. `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp` -> **exit 0**; verified matching `--build-id` pair.

---

## 6. Real Development Progress Delivered in `../kense/klang`

Executed by `aster tui` `/goal` and independently re-verified:

1. **`bench/klang/bench_run.k`** (SHA-256 `c57f41bc3ce0869da12a6748e4893dd302675f0d9ef2e078d41947e74ffe05c5`, Phase 1 Slice 1):
   - Removed duplicate header/imports, eliminated line-93 redundant `as u64` warning, stopped passing C-compiler flags `-O2` and `-DBENCH_N=` to `rustc`.
   - Independent check: `./build/k check bench/klang/bench_run.k` -> **exit 0, 0 warnings**; 18 K/C++/Rust cells (`sum`, `graph_csr`) + `--report-md` verified.
2. **`bench/klang/fuzzgen.k`** (SHA-256 `2d6b7fbf485c3ff9862897c82930dad1507d5959c8b71fdf50e3385ac155dac1`, Phase 2 S1):
   - Fixed `endline()` missing `";\n"` (`fuzzgen.k:54`) and shape 22 duplicate `;` (`fuzzgen.k:287`).
   - Baseline 32/100 failing seeds -> **100/100** pass `check`; **22/22** loop shapes + doubling fallback; **164/164** fresh generated programs pass `check`; **64/64** JIT vs `--no-bce` differential fuzzing runs with 0 discrepancies / 0 crashes / 0 timeouts.
   - Independent check: `./build/k check bench/klang/fuzzgen.k` -> **exit 0, 0 warnings**.
3. **`bench/klang/covscan.k`** (SHA-256 `d45b792ac39b54e70da59d26daa843e0bc388bd5b511e54951b59ef9ddbc9cfa`, Phase 2 S2):
   - Removed 3 redundant `as i64` casts; fixed recursive directory traversal double-consuming descendant subdirectories; aligned cross-doc `§N` citations with `bench/coverage_audit.py`.
   - Independent check: `./build/k check bench/klang/covscan.k` -> **exit 0, 0 warnings**; `./build/k run bench/klang/covscan.k` matches `python3 bench/coverage_audit.py` exactly (`72` sections, `63 / 72 (87.5%)` covered, `9` uncovered, `6` stale citations `§11.4, §25, §4.6, §4.7, §6.10, §6.11`, `3,201` files, `2,905` citations in `87 ms`).
4. **`test/run_tests.py`** (SHA-256 `8e1e3df30109e6529e0b659b73b3edf54294d14bdb080d394c35c382be56b218`, Phase 2 S3):
   - Replaced Python 3.10+ `zip(..., strict=True)` with explicit length check preserving the exact guard on macOS Python 3.9 (`test/run_tests.py:1827`).
   - Scoped `format_sweep` to exclude non-K `bench/cpp`, `bench/rust`, `__pycache__` directories (`test/run_tests.py:2840`).
   - Verified: `python3 test/run_tests.py --profile baseline --cc native --require-clang` -> **exit 0 (`all tests passed`, Clang 21.0.0)**; `./build/k --bce-test -O1 test/optimizer/bce_partial_slices.k` -> **exit 0 (`bce-test: all annotations verified`, `2 0 2`)**; independent `ctest --test-dir build --output-on-failure` -> **12/12 passed (100%, `118.20s`)**.
5. **Working tree protection**:
   - `git -C ../kense/klang rev-parse HEAD` remains `dc026651fbf1c0e15827c4a3ede4527fd9a554e5`.
   - All 29 pre-existing modified tracked files + `test/run_tests.py` (30 total) and exact 6 untracked files retained; cancelled-subagent scratch files from Phase 1 `Ctrl+C` (`_bench_sum_s1f_OWVUIw8N_*` and `build/stage1-verify.*`) cleaned up; zero commits made.

---

## 7. Deep P1/P2 Architectural Optimizations & Live Real-PTY E2E Verification (Round 2)

Following the first-principles architectural audit of the Phase 1–4 execution traces, five surgical P1/P2 optimizations were implemented across `aster-core`, `aster-acp`, and `aster-pager` without weakening any fail-closed invariant, changing any published Rust API (`AgentEvent` remains untouched), or altering Aster's single-writer fact-log philosophy.

### 7.1 Deep Optimization Paired Binary Identities

| Binary | Paired `--build-id` | SHA-256 |
|---|---|---|
| `target/debug/aster` | `aster-cli-pair-v1:e1825937dafcba948cc4156d930b52d4fcdf82c0:aarch64-apple-darwin` | `140b797ca5c567d60dc153bdf267bb8f10d2e079a710480433ab05f050f76211` |
| `target/debug/aster-acp` | `aster-cli-pair-v1:e1825937dafcba948cc4156d930b52d4fcdf82c0:aarch64-apple-darwin` | `5d078bd336b1fa60861ff6456633581f112a62642bffc9d293b10ff4db0c2d8c` |

### 7.2 Changes Implemented (19 Additional Source/Test Files)

1. **Opt 1 (P1 — Workspace Retrieval Negative Cache & No-Op Publish Suppression)**:
   - `crates/code/core/src/workspace/retrieval/reconcile.rs`: Added deterministic per-file negative cache (`RejectedManifestEntry` keyed by `(path, size, modified_ms, language, binary, generated)`) for `TooManyChunks` and `BudgetExceeded` rejections; invalidates on path change/removal, `full_rebuild`, and clears `BudgetExceeded` entries whenever `!removed_paths.is_empty()`. Transient `ReadFailed`/`Other` errors are never negative-cached. Accurate `failed_files` accounting is preserved without re-reading unchanged files or spamming `WARN` logs.
   - `crates/code/core/src/workspace/retrieval/runtime.rs` + `runtime/tests.rs`: Added `last_published_catalog_revision: Option<u64>` so `persistent.publish(snapshot).await` is skipped when `catalog_revision` is unchanged.
   - `crates/code/core/src/workspace/retrieval/tests/lifecycle.rs`: Added `deterministic_too_many_chunks_rejection_is_negative_cached_until_file_changes`.
2. **Opt 2 (P1 — Decouple `memory_retention` from `/goal` Multi-Slice Critical Path)**:
   - `crates/code/core/src/agent_api/conversation_runtime/host_events.rs`, `owned_worker.rs`: Extracted `extract_admitted_memory_text` and spawned `tokio::spawn` background extraction when `current_goal.is_some()` in `ExecutionMode::Detached` (matching `ExecutionMode::Streaming`), while `AgentMemory` retains the `MemoryExtractionTicket` so `session.close()` drains all pending extractions with zero memory loss. Non-goal blocking/detached paths remain synchronous.
   - `crates/code/core/src/agent_api/conversation_runtime/memory_retention_tests/lifecycle.rs` + `support.rs`: Added `goal_slice_finishes_without_blocking_on_slow_memory_extraction_and_drains_on_close`.
3. **Opt 3 (P1 — Lifecycle Completeness: Graceful Active-Turn `/quit` + Safe `reconcile_goal_slices()` on `/goal resume`)**:
   - `crates/terminal/crates/codegen/aster-pager/src/app/event_loop.rs`: Unified all main-loop quit paths through a single exit funnel calling `settle_running_turns_before_quit` (0 ms overhead when idle; sends `acp::CancelNotification` with `trigger="quit"`, `cancelSubagents=true` for active `TurnRunning` agents and awaits `PromptResponse` up to 3s while draining ACP messages so `aster-acp` persists `aster.goal.slice.settled` cleanly). Added `settle_running_turns_before_quit_cancels_active_turns_and_skips_idle`.
   - `crates/code/acp/src/goal.rs`: In `GoalOp::Resume`, when `preview_goal_tick` returns `GoalTickDecisionV1::Reconcile`, invokes `session.reconcile_goal_slices()` — cleanly closing verified clean-orphan slices (zero unsettled tools) to resume ticking, while failing closed (`tick = false`, zero log mutations, `tracing::warn!`) on `Err` (e.g., `goal.receipt_unsettled` for unsettled `NeverReplay` external tools).
   - `crates/code/acp/src/agent/goal_tests.rs` + `planning.rs`: Added `goal_resume_reconciles_clean_orphan_slice_and_fails_closed_on_unsettled_tool`.
4. **Opt 4 (P1 — Typed `GoalEvidenceRejection` + Live `Verifying goal step…` Status Row)**:
   - `crates/code/core/src/fact_control/goal_evidence.rs` + `tests.rs`, `fact_control.rs`, `goal_control.rs`, `goal_control/facts.rs`, `goal_control/facts/step.rs`: Added closed-set `GoalEvidenceRejection` (`RunNotFound`, `UnsettledEffects`, `NoToolReceipts`, `InvalidAdmissionBinding`, `InvalidAttestation`, `VerificationFailed`, `MissingVerificationReport`, `UnboundMutations`, `EvidenceOversized`) with structured `.code()` logging and concise non-waiving `.feedback_criterion()`, `GoalStepPreparation` (with `Box<PreparedDefinition>`), `GOAL_VERIFY_STEP_ID_PREFIX = "goal-verify:"`, and `AgentEvent::StepStart` / `StepEnd` bracketing `check_achievement_with_usage_scoped` (preserving `AgentEvent` unchanged). Added `evaluate_goal_step_evidence_returns_typed_rejection_reasons`.
   - `crates/code/acp/src/goal.rs`, `agent.rs`, `agent/goal_ext.rs`, `agent/turn.rs`, `agent/goal_tests.rs`: Added `GoalSetupPhase::Verifying`, mapped `GOAL_VERIFY_STEP_ID_PREFIX` `StepStart`/`StepEnd` to `aster/goal/setup_activity` (`"verifying"` / `null`) with defensive teardown clearing on turn end/cancel. Added `goal_verify_step_events_emit_verifying_setup_activity_without_affecting_plan_steps`.
   - `crates/terminal/crates/codegen/aster-pager/src/acp/tracker.rs`, `views/turn_status.rs`, `notifications/title.rs`, `app/subagent.rs`, `app/acp_handler/tests/session_routing.rs`: Added `GoalSetupStage::Verifying` rendering `"Verifying goal step…"` on the animated status row (and `"Verifying"` in compact title/subagent labels). Extended `goal_setup_uses_the_animated_status_row` and `goal_setup_activity_is_transient_and_clears`.
5. **Opt 5 (P2 — `mutation_delta` / `effects_recorded` Fidelity)**:
   - `crates/code/core/src/harness_loop.rs` + `progress_delta_tests.rs`: Updated `observe_receipt_path -> bool` and wired `observe_tool_receipt` to increment `self.turn_progress.effects_recorded` only for genuinely new workspace mutations (skipping unchanged, net-zero, and replayed receipts via `progress_tool_receipts`). Added `mutation_delta_counts_real_file_changes_and_skips_unchanged_or_replayed_receipts`.

### 7.3 Rust Verification Suite (Round 2)

1. `cargo fmt -p aster-core -p aster-acp -p aster-pager -- --check && git diff --check` -> **exit 0**.
2. `cargo clippy --locked -p aster-core -p aster-acp -p aster-pager --all-targets --no-deps` -> **exit 0**; zero new warnings on any touched file after resolving two Clippy findings (`Box<PreparedDefinition>` for `clippy::large_enum_variant` and collapsed match guard in `turn.rs`).
3. `cargo test --locked -p aster-core --lib -- workspace::retrieval goal_evidence goal_facade::tests::execution::acceptance goal_facade::tests::execution::evidence goal_facade::tests::execution::automatic verification::tests tools::task::tests::claim_loan verification_metadata_tests progress_delta_tests unchanged_receipt_tests` -> **308 passed, 0 failed** (`goal_evidence` re-verified `8 passed, 0 failed` after final unboxing edit).
4. `cargo test --locked -p aster-core --lib -- memory_retention_tests::lifecycle --test-threads=1` -> **10 passed, 0 failed** (`3.05s`, including `goal_slice_finishes_without_blocking_on_slow_memory_extraction_and_drains_on_close`; note `--test-threads=1` avoids thread-local `TraceCapture` contention during parallel execution).
5. `cargo test --locked -p aster-acp --lib -- goal_tests` -> **23 passed, 0 failed, 2 ignored** (live-model ignored tests).
6. `cargo test --locked -p aster-acp --test goal_resilience_e2e --test tui_913_hermetic` -> **`goal_resilience_e2e`: 4 passed, 0 failed** (`4.00s`); **`tui_913_hermetic`: 11 passed, 0 failed** (`7.51s`, including `shipped_binaries_report_current_version`).
7. `cargo test --locked -p aster-pager --lib -- goal_setup session_routing turn_status settle_running_turns_before_quit` -> **63 passed, 0 failed** (`7.21s`).
8. `python3.12 tests/workspace_dependencies.py` -> **7 passed, 0 failed** (`5.05s`).

### 7.4 Live Real-PTY End-to-End Verification (`kimi-01/k3.1-pro` on `../kense/klang`)

| Run | Purpose | Session ID | Key Observed Live Evidence | Outcome |
|---|---|---|---|---|
| **Test A** (`run-phase5-multislice-e2e`) | 2-stage multi-slice `/goal` end-to-end to `aster.goal.completed` | `ec09d9bf-4cf4-4da6-a861-72d07e05b160` | 3 slices, 2 accepted stages (`seq=33`, `seq=49`), `seq=51 aster.goal.completed` (`目标已完成`), `Worked for 11m38s`, `/goal status -> 目标已完成`, `/quit rc=0` | **PASS** |
| **Test B1** (`run-phase5-graceful-quit`) | Active-turn `/quit` mid-slice (`seq=16 model.turn`, `Thinking…`) | `28b4e5e4-9711-4d1c-93d8-984087a3dc0a` | `/quit` at `t=165.823s` -> `seq=17 aster.goal.slice.settled (outcome=interrupted)` at `t=165.903s` (**80 ms!**) -> `tui_exited rc=0` | **PASS** |
| **Test B2** (`run-phase5-graceful-resume`) | Cold-restart `--resume` after active-turn `/quit` | `28b4e5e4-9711-4d1c-93d8-984087a3dc0a` | `/goal status` rendered `目标进行中 已完成 0/1 项。 下一步：…` with **zero `Reconcile` stranding**; `/quit rc=0` | **PASS** |
| **Test C1** (`run-phase5-orphan-reconcile`) | Simulated clean `SIGKILL` orphan (truncated `seq=17`) -> `/goal resume` | `28b4e5e4-9711-4d1c-93d8-984087a3dc0a` | `/goal resume` safely reconciled `seq=17 aster.goal.slice.settled (outcome=interrupted)` and admitted `seq=18 aster.goal.slice.admitted` in `1.1s`; follow-up active-turn `/quit` settled `seq=22` in `135 ms` (`rc=0`) | **PASS** |
| **Test C2** (`run-phase5-fail-closed-reconcile`) | Real Phase 2 unsettled-tool session (`seq=474` `tool.prepared` `ctest`) -> `/goal resume` | `355c13e6-dc78-4f88-8647-499ee4333605` | **Fail-closed verified**: `aster-acp` logged `goal resume could not safely reconcile open slice; failing closed ... goal.receipt_unsettled`; `.jsonl` remained byte-for-byte identical (`474` lines, SHA-256 `6a3243c7c7ee78bc93db739bd63cbcdcdb3c04ed39320704371f724a7c448305` before & after); `/quit rc=0` | **PASS** |

#### Before vs After Quantitative Comparison (Live PTY Telemetry on `../kense/klang`)

| Metric | Before (Phase 1–3) | After (Round 2 Test A / B / C) | Improvement |
|---|---|---|---|
| `aster-acp` peak RSS | `2,380 MB` (unbounded climb) | `702.2 MB` (steady `604–702 MB` across 13.4m) | **-70.5% RSS** |
| `workspace retrieval catalog is partially indexed` WARN count | `632` warnings | **`1`** warning (startup only) | **-99.84%** |
| Inter-slice transition latency (settled -> next admitted) | `176.2 s` (`memory_retention` stall) | **`0.105 s`** (S1->S2), **`0.204 s`** (S2->S3) | **863x – 1,678x faster** |
| Background `memory_retention` durability | Synchronous (blocked inter-slice path) | **3/3 slices** completed async (`stored` `accepted_items=1`, `2x no_items`, `unproved_write=false`, `abandoned=false`) | **Zero stall, zero memory loss** |
| Judge window UI feedback (`assess_goal_step`) | Frozen `Responding…` (`0` verifying cues) | **`2/2`** judge calls rendered live `Verifying goal step…` spinner + timer in PTY | **100% observable** |
| Evidence rejection feedback | Generic catch-all text | Typed `reason="missing_verification_report"` -> Slice 2 invoked `verification` subagent & passed immediately | **1-slice recovery** |
| Active-turn `/quit` settlement | Orphan unsettled slice -> `Reconcile` stranding | `aster.goal.slice.settled (interrupted)` persisted in **80 ms** -> clean `--resume` (`Advance`) | **Zero stranding** |
| Clean `SIGKILL` orphan vs unsettled-tool `/goal resume` | Both permanently stranded in `Reconcile` | Clean orphan auto-reconciles & advances; unsettled external tool fails closed byte-identically | **Safe recovery + fail-closed preserved** |

- **Workspace & Credential Integrity**: `git -C ../kense/klang status --short | wc -l` remains `36` (exact 30 tracked modified + 6 untracked files, untouched during E2E); `/Volumes/GXF-Q-8T/config.acl` SHA-256 remains `2323b9e852b3669ce7cf1bc93fd8f1195b8255a464e39ba015b526fa89578d8a`; zero stray `aster` / `aster-acp` processes remain.

---

## 8. Explicitly Not Claimed

- **OS / Architecture / Profile**: All Rust builds, tests, and live PTY evaluations ran on **macOS `aarch64-apple-darwin` debug profile** only. Native Linux (`x86_64`/`aarch64`), Windows (`x86_64`), and `--release` builds were not run on this host.
- **Unmodified Subsystems**: `apps/studio` desktop host, `apps/cloud`, `apps/api`, and `apps/control-plane` were not modified, built, or evaluated.
- **Live Sidecar `SIGKILL` Injection**: Test C1 validated clean-orphan `/goal resume` recovery by truncating `seq=17 aster.goal.slice.settled` on disk rather than sending live `SIGKILL` to `aster-acp` mid-flight; Test C2 validated fail-closed refusal against the genuinely mid-`ctest`-aborted Phase 2 session `355c13e6-dc78-4f88-8647-499ee4333605`.
- **Pre-existing Unrelated Findings**: The pre-existing `settlement.rs:272` unit test failure on `HEAD 40659a845`, pre-existing `apps/studio` rustfmt diff, and pre-existing clippy warnings in unmodified files were left untouched outside scope.
- **Git History & Credentials**: No commits were created in `/Volumes/GXF-Q-8T/aster` or `/Volumes/GXF-Q-8T/kense/klang`. `/Volumes/GXF-Q-8T/config.acl` was neither edited nor had any API key printed or saved in logs or artifacts.
