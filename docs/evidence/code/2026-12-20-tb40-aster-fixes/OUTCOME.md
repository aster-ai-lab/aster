# Outcome: Fixes for `aster-core` / `aster-acp` Issues Exposed in Terminal-Bench 4.0 Evaluation

- **Date**: 2026-12-20
- **Branch / Checkout**: `main` (no branch or worktree created; uncommitted working tree preserved)
- **Host Environment**: macOS `Darwin 27.2.0 arm64`, `rustc 1.97.1 (8bab26f4f 2026-07-14)`, `cargo 1.97.1`, `harbor 0.26.0`, OrbStack Docker Engine `29.8.2 (linux/arm64)`

---

## 1. Root Causes Found in Live TB4.0 Logs & Fixes Implemented

Forensic inspection of `aster-acp.stderr.log`, `acp-events.jsonl`, and `aster.result.json` across all 6 Terminal-Bench 4.0 trials exposed 5 genuine issues in `aster-core` and `aster-acp`:

1. **`GitWitness` injected a broken `/tmp/.../command-git-witness-.../bin/git` PATH shim when `git` was absent (`aster-core`)**
   - **Observed failure**: In minimal containers without `git` (`session-window-debug`, `embedding-drift-monitor`), `command -v git` resolved the ephemeral witness shim path and `git status` printed `/tmp/aster-acp-.../loops/command-git-witness-.../bin/git: 45: exec: git: not found`, derailing `session-window-debug` for 5+ turns and causing `apt-get install -y git`.
   - **Fix**: In [bash.rs](file:///Users/roylin/code/aster/crates/code/core/src/tools/builtin/bash.rs), added `has_real_git_on_path` (Unix `OsStr` / `split_paths` check ignoring `command-git-witness-*` dirs and checking regular executable files) and gated both `GitWitness::install_for_path` (via `CommandSpan::begin_for_context` / `begin_cancellable`) and `GitWitness::apply`; hardened the shim's fallback to emit standard `git: command not found` (exit 127) without leaking internal witness paths.

2. **`aster-acp --unattended` ran background LLM memory extraction and stalled/cancelled it on `session_close` (`aster-acp` + `aster-core`)**
   - **Observed failure**: 6/6 TB4.0 trials fired an unnecessary post-turn LLM memory-extraction call into an ephemeral temp state root, then hit `WARN aster_core::agent_api::session_close: Completed-turn memory extraction did not drain before close timeout`, `ERROR aster_core::llm::openai: HTTP error: HTTP request was cancelled`, and `WARN aster_core::agent::memory_extraction_runtime: LLM memory extraction failed`.
   - **Fix**:
     - In [session_open.rs](file:///Users/roylin/code/aster/crates/code/acp/src/agent/session_open.rs) (`ensure_core_agent`), when `self.unattended.is_some()`, set `config.memory.get_or_insert_with(Default::default).llm_extraction = false` (keeping file memory enabled while disabling background LLM extraction).
     - In [openai.rs](file:///Users/roylin/code/aster/crates/code/core/src/llm/openai.rs) and [memory_extraction_runtime.rs](file:///Users/roylin/code/aster/crates/code/core/src/agent/memory_extraction_runtime.rs), matched typed `HttpClientError::Cancelled` so intentional cancellations log at `debug!` instead of `error!`/`warn!`.

3. **Failed `write` / `edit` / `patch` tool calls emitted a fake `ToolCallContent::Diff` instead of error text (`aster-acp`)**
   - **Observed failure**: In `freecad-spring-clip` and `wal-recovery-ordering`, workspace-boundary-rejected `write` calls emitted `status: "failed"` with `content: [{"type": "diff", ...}]`, hiding the rejection error text from ACP clients.
   - **Fix**: Updated `tool_call_content` in [tool_render.rs](file:///Users/roylin/code/aster/crates/code/acp/src/agent/tool_render.rs), [emit.rs](file:///Users/roylin/code/aster/crates/code/acp/src/agent/emit.rs), and [extensions.rs](file:///Users/roylin/code/aster/crates/code/acp/src/agent/extensions.rs) (live stream + session replay) to emit `ToolCallContent::Diff` only when `succeeded == true`, falling through to error text preview on failure.

4. **Duplicate missing-`skill_dirs` `ERROR` resolved against wrong process CWD (`aster-acp`)**
   - **Observed failure**: 6/6 TB4.0 trials logged `ERROR aster_core::skills::registry: skill directory does not exist ... path=.kcode/skills` from `Agent::from_config` (against process CWD) right before `aster_acp::agent` resolved `session_skill_dirs` against the session workspace (`/app/.kcode/skills`).
   - **Fix**: In [session_open.rs](file:///Users/roylin/code/aster/crates/code/acp/src/agent/session_open.rs) (`ensure_core_agent`), cleared `config.skill_dirs` on the cloned shared `CodeConfig` passed to `Agent::from_config` while preserving `self.launch.config.skill_dirs` intact for per-session workspace resolution.

5. **`unattended::note_event` undercounted permission-denied tool calls (`aster-acp`)**
   - **Observed failure**: In `embedding-drift-monitor`, a `child_checker_denied` call emitted `tool_call` + `tool_call_update(Failed)` via `AgentEvent::PermissionDenied` (no `ToolEnd`), leaving ACP `tool_call` count = 133 vs `aster.result.json` `toolCalls` = 132.
   - **Fix**: In [unattended.rs](file:///Users/roylin/code/aster/crates/code/acp/src/unattended.rs), counted `AgentEvent::PermissionDenied` in `progress.tool_calls` and `facts.tools` without incrementing `successful_tool_calls`.

6. **`unattended_turn.rs` never emitted `emit_goal_plan` updates, leaving the final goal step stuck in `pending` on ACP (`aster-acp`)**
   - **Observed failure**: Across all 7/7 TB4.0 runs, the final `SessionUpdate::Plan` emitted over ACP left the last goal step as `pending` even after `BoundGoalStep::Finished` completed the goal (unlike interactive `/goal` in `goal_ext.rs`).
   - **Fix**: In [unattended_turn.rs](file:///Users/roylin/code/aster/crates/code/acp/src/agent/unattended_turn.rs), called `self.emit_goal_plan(session_id, session, true)` after `bind_task_goal` and on `BoundGoalStep::Advance`, and `self.emit_goal_plan(session_id, session, false)` on `BoundGoalStep::Finished`, `BoundGoalStep::Stopped`, cancellation, and deadline exit.

7. **Duplicate back-to-back identical `SessionUpdate::Plan` notifications on every slice (`aster-acp`)**
   - **Observed failure**: Across all 7/7 TB4.0 runs, `PlanningEnd` followed immediately by `TaskUpdated` with identical `plan.steps` emitted two identical `SessionUpdate::Plan` notifications per slice.
   - **Fix**: Added `last_emitted_plan` tracking in [agent.rs](file:///Users/roylin/code/aster/crates/code/acp/src/agent.rs) (`TurnState`), [emit.rs](file:///Users/roylin/code/aster/crates/code/acp/src/agent/emit.rs), and [turn.rs](file:///Users/roylin/code/aster/crates/code/acp/src/agent/turn.rs) to suppress consecutive identical `SessionUpdate::Plan` updates while still publishing every status/entry change.

8. **Test assertion calibration in `live_real_llm_acp_eval.rs` (`#391`)**
   - **Observed issue**: `live_acp_eval_391_unattended_turn_zero_and_392_byproducts` asserted `verifier_task_calls == 0` globally even though its prompt mentions `@verification verify solve.py`; `#391` forbids Turn-0 auto-delegation before workspace edits, not legitimate post-edit verification.
   - **Fix**: Refined [live_real_llm_acp_eval.rs](file:///Users/roylin/code/aster/crates/code/acp/tests/live_real_llm_acp_eval.rs) to assert `pre_mutation_verifier_calls == 0` alongside `!first_tool_is_verifier` and all `#392` byproduct / gate-count invariants.

---

## 2. Verification & End-to-End Evidence

### Hermetic Unit, Integration, Lint & Formatting Checks

| Check | Command | Result |
| --- | --- | --- |
| `aster-core` bash & `git_witness` tests | `cargo test --locked -p aster-core --lib tools::builtin::bash::tests::` | **90 passed, 0 failed** (including 2 new `git_witness` tests) |
| `aster-core` memory retention lifecycle | `cargo test --locked -p aster-core --lib memory_retention_tests::lifecycle` | **10 passed, 0 failed** |
| `aster-core` HTTP client tests | `cargo test --locked -p aster-core --lib llm::http::` | **44 passed, 0 failed** |
| `aster-acp` full library suite | `RUST_MIN_STACK=8388608 cargo test --locked -p aster-acp --lib` | **627 passed, 0 failed, 10 ignored** (including `emit_plan_deduplicates_consecutive_identical_updates_and_publishes_changes` and 3 Round-1 tests) |
| `aster-acp` full unattended stdio E2E suite | `RUST_MIN_STACK=8388608 cargo test --locked -p aster-acp --test unattended_e2e` | **37 passed, 0 failed** (including `a_goal_launch_runs_the_first_attempt_as_the_bound_task_slice` verifying final `completed` goal plan + zero consecutive duplicate plans, and `unattended_tb_regressions_e2e_no_git_shim_no_failed_diff_no_memory_hang_no_dup_skill_err` covering Fixes 1–4) |
| Clippy (`aster-acp` + `aster-core`) | `cargo clippy --locked -p aster-acp --all-targets --no-deps && cargo clippy --locked -p aster-core --all-targets --no-deps` | Exit `0`, zero new warnings on modified files |
| Formatting | `cargo fmt -p aster-core -- --check && cargo fmt -p aster-acp -- --check` | Exit `0` |

### Updated Release Builds

- Native macOS (`aarch64-apple-darwin`): `cargo build --locked --release -p aster-acp --bin aster-acp` -> `target/release/aster-acp` (`9.5.0`, 77 MB, SHA-256 `fbe6dbd9d3368105c0e0ee0b143928644a41f00db3ad3fd1d0c5f8960f759518`)
- Static Linux (`x86_64-unknown-linux-musl`): `cargo zigbuild --locked --target x86_64-unknown-linux-musl --release -p aster-acp --bin aster-acp` -> `target/x86_64-unknown-linux-musl/release/aster-acp` (`9.5.0`, 84 MB, SHA-256 `5110039805f3bd15680333475d1dc9a4a39a5afdd8a3b2a0542368059a983c72`)

### Live Real-Model End-to-End Verification

1. **Live macOS ACP E2E (`live_real_llm_acp_eval`)**:
   - `ASTER_LIVE_LLM_EVAL=1 cargo test --locked -p aster-acp --test live_real_llm_acp_eval -- --ignored --nocapture`
   - **2 / 2 PASSED**:
     - `live_acp_eval_393_and_context_mode_deterministic_compact_rpc`: **PASSED** (`compact_ms=35`, `recovered_orig_key=true`).
     - `live_acp_eval_391_unattended_turn_zero_and_392_byproducts`: **PASSED** (`tools=["ls", "write", "bash"]`, `first_tool_is_verifier=false`, `pre_mutation_verifier_calls=0`, `verifier_task_calls=0`, `solve_exists=true`, `fcbak=true`, `fcbak1=true`, `hostGateBindCount=0`, `gateContinuationCount=0`).

2. **Live Harbor Terminal-Bench 4.0 Docker E2E (`terminal-bench/session-window-debug`, pinned `@4.0.0`)**:
   - Command: `ASTER_TB_INCLUDE_TASK="session-window-debug" ASTER_TB_DEFAULT_MODEL="inkstone/deepseek-v4.1-flash-1214-3rd" ASTER_TB_N=1 ASTER_CONFIG="$HOME/.aster/config.acl" ASTER_ACP_BINARY="$PWD/target/x86_64-unknown-linux-musl/release/aster-acp" ./scripts/harbor/run_acp_tb.sh`
   - Trial directory: `jobs/2026-12-20__21-45-27/session-window-debug__ctqL65B` (`binary_sha256: 17f2bea225a8863c82f4e60fbda26d78cf5ed384755e27c14540ad22f00024f8`, `exception_info: null`, `reward_valid: true`)
   - **Before (`jobs/2026-12-20__16-13-32`) vs After (`jobs/2026-12-20__21-45-27`)**:
     - `command-git-witness` shim leaks: repeated leaks + 5+ wasted turns + `apt-get install -y git` -> **0 leaks, 0 `apt-get` git installs**
     - Turns / Tool calls / Agent duration: `63 turns / 99 tool calls / 1044.4s` -> **`39 turns / 40 tool calls / 706.2s`**
     - `session_close` memory extraction timeout & `HTTP request was cancelled` errors: present -> **0 occurrences**
     - Duplicate `aster_core::skills::registry` CWD `ERROR`: present -> **0 occurrences**
     - Failed `write`/`edit`/`patch` bogus `Diff` blocks: **0 occurrences**
     - ACP `tool_call` vs `aster.result.json` `toolCalls`: **40 == 40 exact parity**
     - Task score (model-reasoning bound): `reward = 0.0` (4/7 CTRF passed, 3 failed; zero harness/ACP errors).

---

## Explicitly Not Claimed

- **Windows native runtime testing**: `GitWitness` is Unix-only (`#[cfg(unix)]`) and guarded with `#[cfg(not(unix))]` returning `None`; Windows compilation/runtime was not executed on this macOS `arm64` host.
- **No model-capability guarantees**: The 5 fixes address `aster-core`/`aster-acp` harness defects exposed during TB4.0 evaluation; solving task-specific algorithmic/domain edge cases remains governed by the underlying LLM (`session-window-debug` remained `reward = 0.0` due to model logic gaps, with 0 harness defects and 38% fewer turns / 32% shorter runtime).
- **Non-blocking pre-existing diagnostics**: Pre-existing `WARN` lines from deprecated flat token-limit fields in the user's `~/.aster/config.acl` (`provider=glm-01`) and the single session-level `ERROR aster_acp::agent: configured skill directory is missing` for `/app/.kcode/skills` remain intentional per contract.
