# First-principles root-cause fixes for GitHub issues #369, #372, and #370

This record covers the three actionable unfixed / partially fixed open Core/ACP/TUI issues from the 2026-12-10 audit of all 20 open issues in `aster-ai-lab/aster`:

- **[#369](https://github.com/aster-ai-lab/aster/issues/369) (P0)**: Static musl `aster-acp` aborted with `SIGABRT` (`member access within null pointer of type 'JSFunctionDef'`) during `program_repo_map`.
  - **Root cause**: All four static musl Zig build definitions across `.github/workflows/ci.yml`, `.github/workflows/release-aster-cli.yml`, and `.github/workflows/release-code.yml` set `CRATE_CC_NO_DEFAULTS=1`, stripping `cc-rs`'s default `-O2`/`-O3`. Without an explicit `-O*` flag, Zig 0.16.0's `zig cc` compiles C dependencies at `-O0` with Clang UBSan (`-fsanitize=undefined`) and Zig's aborting `libubsan` enabled by default. On musl libc, `rquickjs-sys 0.11.0`'s `quickjs.c` includes `cutils.h` before `<stddef.h>`, so `offsetof` falls back to `((size_t)&((type *)0)->field)`, causing `list_entry(el, JSFunctionDef, link)` at `quickjs.c:33866` (`js_create_function`) and `quickjs.c:30007` (`js_free_function_def`) to trap deterministically with `SIGABRT` on every JS script defining a function (including `program_repo_map` and `program_code_search`).
  - **Fix & defense in depth**:
    1. Added `-O2 -fno-sanitize=undefined` to every musl `zig cc` / `zig c++` invocation in `.github/workflows/ci.yml`, `.github/workflows/release-aster-cli.yml`, and `.github/workflows/release-code.yml`.
    2. Added `check_no_ubsan` to `tests/acp_musl.py` and wired it into `tests/cli_musl.py` to fail closed if any static musl release binary embeds Zig/Clang UBSan runtime markers (catching both stripped and unstripped binaries).
    3. Added a workflow contract test in `tests/musl_linker_flags.py` verifying every musl `zig cc` / `zig c++` compiler invocation passes `-O2` and `-fno-sanitize=undefined`.
    4. Added `tools::program_tool::tests::program_repo_map_executes_cleanly_after_timed_out_and_cancelled_programs` in `crates/code/core/src/tools/program_tool/tests.rs` and wired `ci.yml`'s `acp-musl` job to execute it on `x86_64-unknown-linux-musl`.

- **[#372](https://github.com/aster-ai-lab/aster/issues/372) (P1)**: Large non-Git workspaces misclassified successful `bash` recovery after `permission_denied` as `run.tool_refusal_cycle`.
  - **Root cause**: `crates/code/core/src/fact_control/receipts/novelty.rs::information_identity` gated tool-output novelty on `result.has_complete_observation()`, conflating workspace filesystem path-budget overflow (`effects.budget_exceeded == true`) with missing tool execution evidence (`effects.budget_exceeded == false`, explicitly cleared by `receipts.rs` when `source_incomplete`). Because large non-Git workspaces omit `effects.changes` on path-budget overflow, `refusal.rs` observed neither `novel` nor `changed` and aborted a genuine `exit_code=0` recovery as a refusal stall.
  - **Fix**: Added `has_settled_tool_observation` in `crates/code/core/src/fact_control/receipts/novelty.rs` so settled `Succeeded`/`Failed` tool executions with empty `unresolved_external_operations` and `effects.budget_exceeded == true` remain eligible for deduplicated output-observation identity, while `ToolEffectObservationV1::incomplete(...)` (`budget_exceeded == false`), `Denied`/`Unknown`/`Cancelled`, and unresolved external operations still earn zero credit and workspace-mutation proof (`has_complete_observation()`) stays unchanged.

- **[#370](https://github.com/aster-ai-lab/aster/issues/370) (P1)**: Refusing `bash` confirmation in a parallel tool batch broke `/fork` (`prefix fork refuses unfinished tool history`) and previously fabricated a synthetic `"denied"` `TranscriptToolResult`.
  - **Root cause**: `crates/code/core/src/agent_api/transcript.rs::project_entries` previously indexed `calls` by `results.len()` and pushed a synthetic `TranscriptToolResult { ok: false, output: "denied" }` on `confirmation.answered(approved=false)`. That fabricated an execution result for an unexecuted command and did not guard against `tool.prepared` or non-confirming calls. Meanwhile, `crates/code/acp/src/agent/extensions.rs::transcript_replay_notifications` mapped missing tool results to `InProgress` even when `complete == true`.
  - **Fix**: Track `settled` separately from `results` in `transcript.rs::project_entries`; settle a call on `confirmation.answered(approved=false)` only when `needs_confirmation == true`, `!prepared_ids.contains(id)`, and the call ID matches `calls[settled].id`, without fabricating any `TranscriptToolResult`. Update `extensions.rs::transcript_replay_notifications` so an unexecuted call in a `complete == true` batch replays with terminal `ToolCallStatus::Failed` and no fabricated `ToolCallUpdate`.

## Verification Results

Host: macOS arm64, Rust `1.97.1 (8bab26f4f 2026-07-14)`, Zig `0.16.0`, OrbStack Ubuntu 24.04 arm64 VM (`aster-recovery-e2e`).

1. **Exact Linux musl reproduction and verification for #369 (`zig 0.16.0 cc -target aarch64-linux-musl` + OrbStack Linux)**:
   - Unfixed (`-D_GNU_SOURCE`, matching `CRATE_CC_NO_DEFAULTS=1` `-O0`): aborted inside `aster-recovery-e2e` with exact panic `thread 260 panic: member access within null pointer of type 'JSFunctionDef' (aka 'struct JSFunctionDef')` at `rquickjs-sys-0.11.0/quickjs/quickjs.c:33866:15 in js_create_function` (exit 255 / SIGABRT); stripped static binary `5,219,760` bytes; rejected by `acp_musl.check_no_ubsan`.
   - Fixed (`-O2 -fno-sanitize=undefined`): exited 0 (`FULL_OK` / `MUSL_QJS_OK`) inside `aster-recovery-e2e`; stripped static binary `933,456` bytes (5.6× smaller); accepted by `acp_musl.check_no_ubsan`.
2. **Python delivery & musl contracts**:
   - `python3.12 -B tests/workspace_dependencies.py`: 8 passed, 0 failed.
   - `python3.12 -B tests/acp_musl.py`: 4 passed, 0 failed.
   - `python3.12 -B tests/cli_musl.py`: 2 passed, 0 failed.
   - `python3.12 -B tests/musl_linker_flags.py`: 3 passed, 0 failed (checked 8/8 musl `zig cc`/`zig c++` workflow invocations + real `rustc` cross-linking for `aarch64-unknown-linux-musl` and `x86_64-unknown-linux-musl`).
3. **Rust formatting, diff hygiene, lint, workspace check, and focused suites**:
   - `cargo fmt --all -- --check`: exit 0.
   - `git diff --check`: exit 0.
   - `RUST_MIN_STACK=8388608 cargo test --locked -p aster-acp --lib -- plan_replay_tests --test-threads=4`: 6 passed, 0 failed.
   - `cargo test --locked -p aster-core --lib -- fact_control:: tools::program_tool::tests agent_api::transcript::tests agent_api::tests::fact_log::work_policy::confirmation agent_api::tests::fact_log::fork agent_api::tests::fact_log::convergence --test-threads=4`: 392 passed, 0 failed.
   - `cargo test --locked -p aster-acp --test acp_conformance_stdio -- --test-threads=1`: 15 passed, 0 failed.
   - `cargo test --locked -p aster-core --lib -- agent_api::goal_facade::tests --test-threads=4`: 133 passed, 0 failed.
   - `cargo clippy --locked -p aster-core -p aster-acp --all-targets --no-deps`: exit 0 (0 warnings in touched code; existing warnings outside touched lines unchanged).
   - `cargo check --locked --workspace --all-targets`: exit 0.

## Commands

```sh
export PATH="/opt/homebrew/opt/rustup/bin:/opt/homebrew/bin:$HOME/.cargo/bin:$PATH"
cargo fmt --all -- --check
git diff --check
python3.12 -B tests/workspace_dependencies.py
python3.12 -B tests/acp_musl.py
python3.12 -B tests/cli_musl.py
python3.12 -B tests/musl_linker_flags.py
RUST_MIN_STACK=8388608 cargo test --locked -p aster-acp --lib -- plan_replay_tests --test-threads=4
cargo test --locked -p aster-core --lib -- fact_control:: tools::program_tool::tests agent_api::transcript::tests agent_api::tests::fact_log::work_policy::confirmation agent_api::tests::fact_log::fork agent_api::tests::fact_log::convergence --test-threads=4
cargo test --locked -p aster-acp --test acp_conformance_stdio -- --test-threads=1
cargo test --locked -p aster-core --lib -- agent_api::goal_facade::tests --test-threads=4
cargo clippy --locked -p aster-core -p aster-acp --all-targets --no-deps
cargo check --locked --workspace --all-targets
```

## Explicitly not claimed

- A full `x86_64-unknown-linux-musl` `aster-acp` release build and CI `acp-musl` workflow run on GitHub Actions Linux runners has not yet been executed; the Linux musl QuickJS reproduction and `check_no_ubsan` before/after proof ran on `aarch64-linux-musl` in OrbStack using the exact pinned `zig 0.16.0` toolchain and `rquickjs-sys 0.11.0` sources.
- No changes were committed, pushed, released (`9.4.4`/`0.5.4`), or commented/closed on GitHub issues.
- The 14 Desktop/Studio `v0.2.5` issues (`#311`, `#324–#327`, `#335–#338`, `#347`, `#354–#358`), the `#340` unmeasured Desktop latency baseline issue, and the already-published `#360`/`#363` issues were not modified.
