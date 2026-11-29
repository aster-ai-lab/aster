# Aster Comprehensive Evaluation & First-Principles Optimization Outcome

Date: 2026-11-29
Target Host: macOS `aarch64-apple-darwin` (debug profile)
Live Model Under Evaluation: `kimi-01/k3.1-pro` (via `/Volumes/GXF-Q-8T/config.acl`)
Prior Resilience Baseline: [P0-P3 Resilience Outcome](../2026-11-29-goal-resilience-p0-p3/OUTCOME.md)

## 1. Optimizations Implemented (Preserving Core Philosophy)

All changes preserve Aster's append-only verifiable Fact Log, `Fail Closed` boundary enforcement, closed wire sets, shrink-only ratchets, and frozen evaluation prompts, graders, and fact schemas (`GOAL_FACT_SCHEMA_V1`, `turn_facts`).

1. **Opt 1 — 任务完成能力 + 自愈能力: Single-Shot Reasoning-Only Truncation Recovery**
   - File: `crates/code/core/src/fact_control.rs` (`LiveCompletion::complete` loop)
   - Root cause: When a reasoning model spends the entire `output_token_limit` on internal reasoning (`response.output_truncated()` with empty visible text and empty `tool_calls`), the loop previously terminated immediately into `ForcedStop::ResponseTruncated`.
   - Fix: Tracks `reasoning_truncation_recovered` and `active_client`. On the first empty truncated reasoning-only response (while not cancelled), switches `active_client` to `with_minimal_reasoning()`, applies pending run controls, appends `[host] The previous response exhausted the output token limit during reasoning before emitting a tool call or answer. Keep reasoning brief and immediately emit the required tool call or concise answer.`, and retries once. A second consecutive empty truncated response fails closed cleanly without looping.
   - Hermetic test: `agent_api::tests::fact_log::convergence::reasoning_only_truncation_recovers_once_with_minimal_reasoning_and_fails_closed_twice`.

2. **Opt 2 — 消耗 + 速度: Cross-Turn Prompt Prefix Stability & Active-Window Memory Deduplication**
   - Files: `crates/code/core/src/fact_control.rs` (`CachedTurnPrompt`, `PromptPrefixCache`, `MAX_PROMPT_PREFIX_CACHE_ENTRIES = 64`, `cached_prompt_overrides_and_active_memories`, `assemble_turn_prompt_context`), `crates/code/core/src/fact_control/model_call.rs` (`model_context_excluding`), `crates/code/core/src/agent/turn_context.rs`, `crates/code/core/src/agent/turn_context/memory.rs` (`recall_memory_context_excluding`), plus session runtime wiring (`agent_api.rs`, `session_builder.rs`, `conversation_runtime.rs`, `owned_fact.rs`, `turn_outcome.rs`, `child_run.rs`).
   - Root cause: Multi-turn sessions only overrode `prompt_override` for the latest turn, causing prior turns' injected `<context type="Memory">` prefixes to revert or churn across later turns (invalidating upstream KV cache), while re-recalling identical memory items in subsequent turns before compaction.
   - Fix: Caches rendered per-turn prompts keyed by `(compaction_summary, message_prefix)` and restores every matching prior turn's byte-identical prefix in the current uncompacted window, while excluding already-active memory IDs from later turns' recall until compaction rotates the summary window.
   - Hermetic test: `agent_api::tests::fact_log::convergence::cross_turn_memory_prefix_stays_byte_identical_and_dedups_until_compaction`.

3. **Opt 3 & Opt 3b — 速度 + 并发吞吐: Concurrent Turn-1 Title Generation & Stateless HTTP Provider Concurrency**
   - Files:
     - `crates/code/core/src/agent_api/session_title_runtime.rs` (`generate_first_turn_title`, extracting `generate_session_title_inner`)
     - `crates/code/acp/src/agent/protocol.rs` (`AsterCodeAgent::prompt` spawns `inflight_title` concurrently on empty-history Turn 1 when `generateTitle == true` and `output_schema.is_none()`, with `title_cancel` + `drop_guard` immediate cancellation on failure/cancel)
     - `crates/code/core/src/llm/mod.rs` (`STATELESS_HTTP_GENERATION_CONCURRENCY = 4`)
     - `crates/code/core/src/llm/openai.rs`, `crates/code/core/src/llm/anthropic.rs`, `crates/code/core/src/llm/gemini/transport.rs`, `crates/code/core/src/llm/zhipu.rs`
   - Root cause uncovered by concurrency testing: `LlmClient::model_generation_concurrency()` defaulted to `ModelGenerationConcurrency::single_flight()` (`max_concurrency = 1`) and was not overridden by stateless HTTP API clients (`OpenAIClient`, `AnthropicClient`, `GeminiClient`, `ZhipuClient`). Consequently, `task_scheduler`'s `ModelGenerationPool` serialized `generate_first_turn_title`, `stream_turn`, background memory extraction, follow-up suggestions, and sibling subagents into sequential HTTP execution (`350ms + 350ms -> 771.5ms` before Opt 3b).
   - Fix: Stateless HTTP API clients now advertise bounded concurrency `4` (`STATELESS_HTTP_GENERATION_CONCURRENCY`), while account-bound OAuth transport (`CodexLoginClient`) and unknown custom `LlmClient` implementations retain conservative `single_flight()`.
   - Hermetic test: `agent::goal_tests::turn_1_session_title_overlaps_concurrently_and_cancels_on_failure` (proves `350ms + 350ms` overlap finishes in `0.61s` total alongside fast Turn-1 HTTP 400 cancellation of a `5s` in-flight title request).

---

## 2. Paired Binary Identities

| Stage | `--build-id` | `target/debug/aster` SHA-256 | `target/debug/aster-acp` SHA-256 |
| --- | --- | --- | --- |
| **Baseline** | `aster-cli-pair-v1:d729f14f4cf2b1f2151fcba2bdb3f3d2c75f8bf5:aarch64-apple-darwin` | `98b65f0dc4b63efa37177bb9c9e300cf29d1ba5a2c78873e5cfcd51e6d496681` | `e2c6bc4ea8f29eb1c26a924bf161c4197da236dcbd541c8ba3e69a44fef3c11e` (frozen relay pair binary: `d3ef1c57f8810596423687667682d22b78891f2762cbfb8c08c7968f68007df4`) |
| **After (Opt 1–3b)** | `aster-cli-pair-v1:b29a666452a8e019d4a74250c6afa66dac51a430:aarch64-apple-darwin` | `ecef0e05d7e1e0a60b3882bc969f54e23e1f4de25437a9d231e4cc8bb312999d` | `f90975c3f97970099caaed05df25e355a01411e3e5c9e14bd415f83f574aae4a` (frozen relay pair binary: `339cf7be7dbb5329fa57a3bf18f292e1c4b6ce2f42e5b52d650949baa43d045b`) |

---

## 3. Quantitative Before / After Comparison (4 Dimensions)

### A. Deterministic Unit & Hermetic E2E Suites (任务完成能力 / 自愈能力 / 并发与稳定)

| Suite / Case | Dimension | Baseline | After (Opt 1–3b) | Notes |
| --- | --- | --- | --- | --- |
| `aster-core --lib` (`convergence ... provider_fairness`) | 任务完成 + 自愈 + 缓存 + 调度 | Not separately snapshot before Opt edits | **291 passed, 0 failed, 5 ignored** (`7.00s`) | Includes new Opt 1 & Opt 2 unit proofs + 18/18 `admission`/`scheduler`/`provider_fairness` |
| `aster-acp --lib goal` | 目标控制 + 并发标题 | Not separately snapshot before Opt edits | **44 passed, 0 failed, 2 ignored** (`3.02s`) | Includes `turn_1_session_title_overlaps_concurrently_and_cancels_on_failure` (`0.61s` vs `771.5ms` serialized pre-Opt-3b) |
| `shipped_tui_e2e -- recovery_e2e self_heal mid_turn_sidecar_crash` | 自愈能力 + 恢复速度 | **7 passed, 0 failed** (`7.26s`) | **7 passed, 0 failed** (`4.33s`) | `-2.93s` (`-40.4%` test wall) on paired binary crash/self-heal/read-recovery |
| `goal_resilience_e2e` | 目标规划/拒绝/超时自愈 | (Verified in P0-P3) | **4 passed, 0 failed** (`3.96s`) | Zero regressions |
| `tui_913_hermetic` | TUI 端到端契约 | — | **11 passed, 0 failed** (`6.58s`) | Zero regressions |
| `unattended_e2e` | 非交互 ACP 运行契约 | — | **35 passed, 0 failed** (`10.67s`) | Zero regressions |

### B. Live `kimi-01/k3.1-pro` End-to-End Benchmarks (`N = 1` single-shot real-LLM runs)

#### 1. `long_horizon_real_llm -- real_native_file_workflow_multiple_user_turns` (6-Turn Disk Workflow)

| Metric | Baseline (`ec85380a`) | After (`ad8979eb`) | Delta / Interpretation |
| --- | --- | --- | --- |
| Verdict (`status` / `semantic_oracle`) | `pass` (`6/6` turns `true`) | `pass` (`6/6` turns `true`) | **Preserved 6/6 task completion** |
| Run elapsed (`elapsed_ms`) | `186,899 ms` | **`182,258 ms`** | **`-4,641 ms` (`-2.48%` faster)** despite 3.08x more tool calls |
| Harness test wall | `315.24s` | **`263.16s`** | **`-52.08s` (`-16.52%`)** |
| Upstream HTTP calls | `25` | `31` | `+6` (stochastic fine-grained exploration) |
| Tool calls / Permission requests | `13` / `6` | `40` / `7` | Model issued 40 smaller calls vs 13 batched calls |
| Prompt tokens | `166,976` | `243,251` | Higher total volume driven by 31 vs 25 turns/calls |
| Cache read tokens | `155,101` (**`92.89%`**) | `226,477` (**`93.10%`**) | **`+0.21 pp` higher prompt cache hit rate** under Opt 2 + deeper 31-call trace |
| Uncached prompt tokens (`prompt - cache_read`) | `11,875` | `16,774` | `541` uncached/call vs `475` baseline (`+4.9k` across `+6` extra upstream calls) |
| Completion tokens (`reasoning`) | `4,506` (`2,410`) | `6,133` (`2,905`) | Zero 4096-cap truncations |
| Total tokens | `171,482` | `249,384` | Higher due to 40 vs 13 LLM-chosen tool steps; wall time still faster |

#### 2. `aster_tui_live_e2e -- kimi_01_` (2 Live Paired TUI + ACP Cases)

| Metric | Baseline | After |
| --- | --- | --- |
| Pass / Fail | **2 passed, 0 failed** | **2 passed, 0 failed** |
| Suite wall time | `105.85s` | `131.99s` (`+26.14s` stochastic model variance) |
| Per-case settled turn `prompt_tokens` (After) | *(not separately extracted at baseline)* | Case 1 (`kimi-01-operation-lifecycle`): `6,323` & `6,733`; Case 2 (`kimi-01-crash-self-heal`): `12,796` & `6,540` |

#### 3. `deloop_real_llm -- changing_external_batches_survive_compaction_in_one_real_acp_run` (16K Context, 4096 Output Cap)

| Metric | Baseline (`556c1268`) | After (`9c8cf6f4`) | Delta / Interpretation |
| --- | --- | --- | --- |
| `workflow_pass` / `oracle_correct` | `true` / `true` | `false` / `false` | See variance note below: v2–v4 matched `expected` exactly; Kimi miscomputed v1 (`185` vs `189`) & v5–v7 across 6 compactions without `bash` |
| `mechanism_exercised` (`same_argument_information_identities`) | `false` (`4` / `7`) | **`true` (`7` / `7`)** | **After exercised all 7/7 identical-arg feed reads through compaction** |
| `published_versions` / `completed_feed_reads` | `7` / `7` | `7` / `7` | Complete 7/7 feed progression |
| `compactions` | `5` | `6` | 1 extra compaction due to carrying 7 identical-arg reads |
| Run elapsed (`elapsed_ms`) | `339,936 ms` | **`317,109 ms`** | **`-22,827 ms` (`-6.72%` faster)** |
| Harness test wall | `461.88s` | **`422.78s`** | **`-39.10s` (`-8.47%`)** |
| Upstream calls | `16` | `17` | `+1` |
| Total tokens | `142,541` | **`139,711`** | **`-2,830` (`-1.99%`)** |
| Prompt tokens | `126,725` | **`124,007`** | **`-2,718` (`-2.14%`)** |
| Cache read tokens | `70,960` (`56.00%`) | `68,306` (`55.08%`) | Nearly identical (`-0.92 pp` with 6 vs 5 compactions) |
| Uncached prompt tokens | `55,765` | **`55,701`** | `-64` |
| Completion tokens (`reasoning`) | `15,816` (`10,783`) | **`15,704`** (**`9,931`**) | **`-852` reasoning tokens (`-7.90%`)** |
| `4096` cap truncations (`hit_4096_cap`) | `0` | `0` | Opt 1 fallback not triggered during run |

Note on `deloop_real_llm` (`oracle_correct` variance): Expected feed data (`999,024` total cents; v1 `189` units ... v7 `477` units) was identical in both runs. In Baseline, Kimi invoked `bash` scripts partway through (`same_argument_information_identities: 4` -> `mechanism_exercised: false`, `oracle_correct: true`). In After, Kimi strictly followed `"seven sequential feed snapshots using identical read arguments"` (`same_argument_information_identities: 7` -> `mechanism_exercised: true`) across 6 16K compactions and transcribed/computed final totals without running a script, hitting exact numbers on batches 2–4 while misreading/miscomputing v1 (`185` units) and v5–v7. No code path in Opt 1–3b alters compaction summarization or arithmetic. Both runs exit 101 (`pass: false`) per the test's strict conjunction `workflow_pass && mechanism_exercised`.

---

## 4. Exact Post-Opt Verification Commands & Results

1. Format & lint:
   - `cargo fmt -p aster-core -p aster-acp -p aster-shell -p aster-pager -- --check` -> **PASS** (`exit 0`)
   - `cargo clippy --locked -p aster-core --lib --no-deps && cargo clippy --locked -p aster-acp --all-targets --no-deps` -> **PASS** (`exit 0`, zero new warnings in modified files)
2. Core & ACP unit tests:
   - `cargo test --locked -p aster-core --lib -- convergence tool_history_tests session_title goal_facade::tests::execution::planning structured error::tests llm::admission agent_api::tests::scheduler tools::task::tests::provider_fairness` -> **291 passed, 0 failed, 5 ignored** (`7.00s`)
   - `cargo test --locked -p aster-acp --lib goal` -> **44 passed, 0 failed, 2 ignored** (`3.02s`)
   - Broader owner-lifetime & checkpoint export checks:
     - `cargo test --locked -p aster-core --lib owner_lifetime_tests -- --skip checkpoint_failure_tests` -> **45 passed, 0 failed** (`1.11s`)
     - `cargo test --locked -p aster-core --lib -- loop_source knowledge_projection goal_facade::tests::execution::deadline::persistence` -> **14 passed, 0 failed** (`6.36s`)
3. Paired binaries & hermetic E2E:
   - `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp` -> **PASS**
   - `ASTER_TUI_BIN="$PWD/target/debug/aster" ASTER_ACP_BIN="$PWD/target/debug/aster-acp" cargo test --locked -p aster-acp --test shipped_tui_e2e -- recovery_e2e self_heal mid_turn_sidecar_crash --nocapture` -> **7 passed, 0 failed** (`4.33s`)
   - `cargo test --locked -p aster-acp --test goal_resilience_e2e --test unattended_e2e --test tui_913_hermetic` -> **`goal_resilience_e2e`: 4 passed, 0 failed** (`3.96s`); **`tui_913_hermetic`: 11 passed, 0 failed** (`6.58s`); **`unattended_e2e`: 35 passed, 0 failed** (`10.67s`)
4. Real-LLM (`kimi-01/k3.1-pro`) E2E:
   - `long_horizon_real_llm -- real_native_file_workflow_multiple_user_turns --ignored --exact --test-threads=1` -> **1 passed, 0 failed** (`263.16s`, `elapsed_ms: 182258`, evidence in [ad8979eb/result.json](./after/native-multiturn-diagnostic-ad8979eb-54a9-4b03-92e8-bf9ebecc997d/result.json))
   - `aster_tui_live_e2e -- kimi_01_ --ignored --test-threads=1` -> **2 passed, 0 failed** (`131.99s`)
   - `deloop_real_llm -- changing_external_batches_survive_compaction_in_one_real_acp_run --ignored --exact --test-threads=1` -> **exit 101** (`422.78s`, `elapsed_ms: 317109`; `workflow_pass: false`, `mechanism_exercised: true`, evidence in [9c8cf6f4/result.json](./after/deloop-changing-feed-9c8cf6f4-1c1f-4b36-972e-7999f8c67313/result.json))
5. Hygiene:
   - `git diff --check` -> **PASS** (`exit 0`, clean)

---

## 5. Pre-Existing Untouched Findings

All three pre-existing test/harness failures discovered during Wave 1 were **fixed and verified** in Wave 2 (see Section 7 below). Remaining test targets not executed in Wave 2 are scoped in Section 6 (`Explicitly Not Claimed`).

---

## 6. Explicitly Not Claimed

- **Statistical significance across stochastic live-LLM runs**: Only `N = 1` baseline and `N = 1` after run were executed per Wave 1 live `kimi-01/k3.1-pro` multi-turn/deloop benchmark, and `N = 1` Wave 2 `perf_probe`; single-sample differences (such as 40 vs 13 tool calls in `long_horizon_real_llm`, `+26.1s` in `aster_tui_live_e2e`, or mental-arithmetic variance in `deloop_real_llm`) reflect natural LLM sampling variance in addition to code changes. Wave 2 did not re-run the multi-turn `long_horizon_real_llm`, `aster_tui_live_e2e`, or `deloop_real_llm` live suites (their latest artifacts remain from Wave 1 build `b29a6664...`).
- **Release-profile throughput & non-macOS targets**: All builds and runs executed on debug-profile binaries on `aarch64-apple-darwin` (macOS); Windows and Linux native runtime behavior and release-build benchmarks were not run.
- **Contract modifications**: Frozen prompts, graders, `GOAL_FACT_SCHEMA_V1`, and `turn_facts` were not altered.

---

## 7. Wave 2 Addendum — Pre-Existing Fixes, Compaction Resilience (Opt 4), & Concurrent Context/Memory Assembly (Opt 5)

### A. Fixes Landed for Pre-Existing Test / Harness Defects

1. **Fix 1 — `checkpoint_failure_tests.rs` (10/10 timeout resolved)**:
   - File: `crates/code/core/src/agent_api/run_admission/owner_lifetime_tests/checkpoint_failure_tests.rs`
   - Cause & Fix: Commit `3c70dff6d` introduced `text_only` repair when no tools remain (`tools.is_empty()`), intercepting `TwoResponses`'s denied `read` tool call under `PermissionPolicy::new().deny("*")`. Narrowed the test policy to `.allow("glob(*)").deny("read(*)").deny("bash(*)")` so `text_only == false` while keeping `read` and `bash` strictly denied (`deny` evaluated before `allow`), restoring all 10 checkpoint/committer failure scenarios without altering `read_only_delivery.rs` guarantees.
2. **Fix 2 — Unblocked Full `aster-core --all-targets` Compilation (`sha256_hex`)**:
   - Files: `crates/code/core/tests/test_scoped_batch_read_real_llm.rs`, `crates/code/core/tests/test_tool_effect_receipts_real_llm.rs`, `crates/code/core/tests/tool_effect_receipts_live/mod.rs`, `crates/code/core/tests/task_speed/goal_step.rs`, `crates/code/core/examples/workspace_retrieval_aster.rs`.
   - Fix: Replaced unresolved `sha256::digest(...)` calls with `sha2::Sha256` hex formatting, making `cargo clippy --locked -p aster-core --all-targets --no-deps` compile and pass across every lib, bin, test, and example target.
3. **Fix 3 — `perf_probe.rs` `LocalSet` & Live Probe Execution**:
   - File: `crates/code/acp/tests/perf_probe.rs`
   - Fix: Wrapped `AsterCodeAgent::new` / `acp::Agent::new_session` / `acp::Agent::prompt` calls inside `tokio::task::LocalSet::new().run_until(...)`, resolving the pre-existing `spawn_local called from outside of a task::LocalSet` panic.

### B. Additional Optimizations (Opt 4 & Opt 5)

4. **Opt 4 — Compaction Minimal Reasoning Parity & Single-Shot Reasoning-Truncation Recovery**:
   - File: `crates/code/core/src/compaction.rs` (`complete_compaction_summary`, called by both `compact_messages` and `summarize_folded_prefix`).
   - Fix: Consistently routes both compaction paths through `with_minimal_reasoning()` (`compact_messages` previously missed this optimization that `fact_control/compaction.rs` applied) and performs one bounded retry with `[host]` brief-reasoning guidance if the compaction response returns `output_truncated()` with empty visible text; a second consecutive empty truncated response still fails closed (`ForcedStop::ResponseTruncated`), and nonempty truncated outputs continue rejecting immediately.
   - Hermetic test: `compaction::tests::compaction_uses_minimal_reasoning_and_recovers_once_from_reasoning_only_truncation`.
5. **Opt 5 — Concurrent Turn Context & Dual Memory Recall Assembly**:
   - Files: `crates/code/core/src/agent/turn_context.rs` (`prepare_turn_context_with_excluded`), `crates/code/core/src/agent/turn_context/memory.rs` (`RecalledMemoryContext`, `recall_memory_context_excluding`).
   - Fix: Replaced sequential `resolve_prompt_context` -> `recall_similar` -> `query_active_context_with_cancellation` awaits with `tokio::join!` concurrency across both levels (provider resolution in parallel with memory recall, and V1 `recall_similar` in parallel with V2 durable memory query), while preserving strict `FailClosed` provider error propagation prior to `emit_recalled` and identical `ContextResult` ordering.
   - Hermetic test: `agent::turn_context::tests::prepare_turn_context_runs_providers_and_memory_recall_concurrently` (200ms provider + 200ms memory store overlap cleanly in `< 350ms`).

### C. Wave 2 Paired Binary Identity & Verification Results

- **Wave 2 `--build-id`**: `aster-cli-pair-v1:16f0cf930e44b07477bbe1574d3193199c53d143:aarch64-apple-darwin`
  - `target/debug/aster` SHA-256: `e84a7f623aa59e115463aa719801ae17d9ca309b5cf48672e08fd5bf2d4ff04e`
  - `target/debug/aster-acp` SHA-256: `34aa63160704c8a7b855f36e60bc33f6d1159502970cf0855462a729f97f20bf`
- **Verification commands & counts (after final edit)**:
  1. `cargo fmt -p aster-core -p aster-acp -p aster-shell -p aster-pager -- --check` -> **PASS** (`exit 0`)
  2. `cargo test --locked -p aster-core --lib -- checkpoint_failure_tests turn_context read_only_delivery compaction convergence tool_history_tests session_title goal_facade::tests::execution::planning structured error::tests llm::admission agent_api::tests::scheduler tools::task::tests::provider_fairness` -> **418 passed, 0 failed, 6 ignored** (`9.79s`, including **10/10** `checkpoint_failure_tests`, `read_only_delivery`, Opt 4 compaction tests, and Opt 5 concurrent context test)
  3. `cargo test --locked -p aster-core --test test_scoped_batch_read_real_llm -- source_byte_oracle_refuses_partial_stale_or_incorrect_effects` -> **1 passed, 0 failed** (`0.01s`)
  4. `cargo test --locked -p aster-acp --lib goal` -> **44 passed, 0 failed, 2 ignored** (`3.05s`)
  5. `cargo clippy --locked -p aster-core --all-targets --no-deps && cargo clippy --locked -p aster-acp --all-targets --no-deps` -> **PASS** (`exit 0`, zero warnings in files edited across Waves 1–2)
  6. Hermetic E2E suites:
     - `shipped_tui_e2e -- recovery_e2e self_heal mid_turn_sidecar_crash` -> **7 passed, 0 failed** (`4.00s`)
     - `goal_resilience_e2e` -> **4 passed, 0 failed** (`4.06s`)
     - `tui_913_hermetic` -> **11 passed, 0 failed** (`6.85s`)
     - `unattended_e2e` -> **35 passed, 0 failed** (`10.85s`)
  7. Live `perf_probe` (`ASTER_CONFIG_FILE=/Volumes/GXF-Q-8T/config.acl ASTER_DEFAULT_MODEL=kimi-01/k3.1-pro ASTER_TEST_MODEL=kimi-01/k3.1-pro cargo test --locked -p aster-acp --test perf_probe -- --ignored --nocapture --test-threads=1`):
     - **1 passed, 0 failed** (`6.75s`)
     - Turn 1 latency: **`3.4947s`** (`events_drained_ms=3488`, `join_ms=0`)
     - Turn 2 latency: **`3.0122s`** (`events_drained_ms=3006`, `join_ms=0`)
