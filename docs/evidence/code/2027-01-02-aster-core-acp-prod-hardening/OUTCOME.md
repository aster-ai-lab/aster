# Aster Core & ACP Production Hardening (`D1-D8` Root-Cause Fixes)

Date: 2027-01-02
Toolchain: `k v0.9.3 (runtime 2cc3ef25422c)` on macOS `arm64` (`darwin-arm64`)
Origin Audit: `docs/evidence/code/2027-01-02-tb4-953-defect-discovery/OUTCOME.md`

## Root-Cause Fixes Implemented

1. **D1 [P0 — Auto-Compaction Crash (`Invalid model summary`)]** — `k/packages/aster_core/compaction.k`
   - Added `summary_issue()` for explicit failure classification (`provider_failure`, `tool_call`, `invalid_tool_name`, `refused`, `empty_summary`, `oversized_summary`) and `fallback_snapshot()` for UTF-8-boundary-safe deterministic tail slicing.
   - Both `context::compact()` and `context::manual()` now fall back cleanly to `mode: "deterministic_fallback"` (preserving sealed obligations and recording `fallback_reason`) instead of aborting long-running sessions with JSON-RPC `-32603`. Cancellation (`sync::cancel_token_is_canceled`) still aborts immediately.

2. **D2 [P0 — `host_gate_bound` Loop Crash (`Repeated or excessive host admission digest`)]** — `k/packages/aster_core/admission.k`
   - Lowered `admission::bind()` cap from `8` to `3` and replaced fatal error return on cap or repeated digest with graceful completion (`next.clear(); return true;`), allowing `unattended_run` to terminate cleanly with `end_turn` instead of `-32603`.
   - Clarified the bind instruction to verify without creating temporary files in the workspace.

3. **D3 [HIGH — `rm -rf` Workspace Subdir False Positive]** — `k/packages/aster_core/shell_risk.k`, `k/packages/aster_core/boundary.k`
   - Added `strip_workspace_prefix(work, word)` (also handling macOS `/private/var/...` and `/private/tmp/...` canonical aliases) and `workspace_subdir(work, word)` to admit static, non-glob, traversal-free subdirectories strictly beneath `work` (e.g. `rm -rf /app/__pycache__` when `work == "/app"`, or `rm -rf /var/folders/.../ws/__pycache__` when `work == "/private/var/folders/.../ws"`), while keeping the workspace root itself, globs, traversals, and external paths hard-denied.
   - Passed `run.workspace[..]` to `shell_risk::inspect_command()` in `boundary.k` for consistent interactive and unattended behavior.

4. **D4 [HIGH — `inline_interpreter` Policy Inconsistency & Flag False Positive]** — `k/packages/aster_core/shell_risk.k`, `k/packages/aster_core/executor.k`
   - Narrowed `-c` matching in `shell_risk.k` to short flags (`!starts_with(word, "--") && starts_with(word, "-") && contains(word[1..], 'c')`), eliminating false positives on `--check` / `--check-hash-based-pycs`.
   - In `executor.k`, admitted standalone `inline_code && !expansion_review` in `--unattended` YOLO (`run.unattended && run.mode == 3 && !hard_denied`) consistently with heredocs, while preserving one-time interactive review for interactive sessions and denial for non-YOLO unattended modes.

5. **D5 [HIGH — Read-Only Absolute-Path Glob False Positive]** — `k/packages/aster_core/shell_risk.k`
   - Added `workspace_glob(work, word)` and `safe_abs_readonly_glob(word)` so read-only commands (`grep`, `rg`, `find`) may scan non-sensitive absolute paths (e.g. `/proc/[0-9]*/cmdline`) and workspace-internal globs are not hard-denied as `catastrophic_operation`.
   - Hardened `sensitive()` with `ends_with(part, ".env")` so globs like `grep token /etc/*.env` remain strictly blocked.

6. **D6 [MEDIUM — `patch` Bare `@@` Context-Only Hunk Support]** — `k/packages/aster_core/patch_text.k`
   - Added `is_context_header()` and `resolve_context_hunk()` to support unique forward-matched bare `@@` and `@@ <section>` hunks, failing closed with explicit diagnostics on zero matches or ambiguous (>1) matches while preserving strict range validation for numbered hunks.

7. **D7 [Preserved Intentional Contract]** — `k/packages/aster_core/agent.k`
   - Confirmed via `crates/code/acp/tests/local_model_responses_stdio.rs:217` and `crates/rust-reference/acp/src/agent/turn.rs:1227` that `"usageIsIncomplete":true` is an intentional contract because `usage_payload()` does not compute USD cost pricing; left unchanged.

8. **D8 [ACP Protocol `initialize.agentInfo`]** — `k/apps/aster-acp/protocol.k`
   - Added `"agentInfo":{"name":"aster-acp","version":"<ACP_VERSION>"}` to the `initialize` response so ACP clients and `aster-desktop` (`acp_runtime.k:694`) receive the real agent identity and version.

9. **Lockfile & Regression Tests**
   - Updated `k/k.lock` via `k lock --offline`.
   - Added unit regression tests in `k/tests/shell_risk_test.k`, `k/tests/file_text_test.k`, and `k/tests/core_test.k`.

## Verification Commands & Results

1. **Focused K Unit Tests (26/26 PASS)**:
   ```bash
   (cd k && "$K" lock --offline && "$K" test tests/shell_risk_test.k tests/file_text_test.k tests/core_test.k --build)
   ```
   Result: `test result: ok. 26 passed; 0 failed; 0 skipped; 0 filtered out (164485 ms)`

2. **Native `aster-acp` Build & Isolated ACP Turn Smoke Test (PASS)**:
   ```bash
   python3 scripts/kact/candidate.py smoke
   ```
   Result: Built `target/k-candidates/darwin-arm64/run-qwunojmo/aster-acp`; `Text transport passed`.

3. **Real Compiled `aster-acp` Binary 7-Scenario E2E Verification (7/7 PASS)**:
   - Exercised real JSON-RPC stdio, real HTTP SSE streaming (local deterministic OpenAI mock), real filesystem, and real shell execution against `target/k-candidates/darwin-arm64/run-qwunojmo/aster-acp`:
     - D8: `initialize.agentInfo == {'name': 'aster-acp', 'version': '9.5.3'}`
     - D1: Auto-compaction triggered at `115000/128000` with empty summary (`completion_tokens=0`) -> `context_compacted` emitted via deterministic fallback, zero `-32603` crash
     - D2: `host_gate_bound` fired (`gate_binds=1`) -> repeated digest stopped cleanly with `stopReason == "end_turn"`, zero `-32603` crash
     - D3: `rm -rf <ws>/__pycache__` deleted `__pycache__`; negative check `rm -rf <ws>` still hard-blocked with `catastrophic_operation`
     - D4: `python3 -c "print('D4_INLINE_OK')"` executed cleanly in `--unattended`
     - D5: `grep -l value <ws>/*.py` executed cleanly without wildcard refusal
     - D6: `patch` with bare `@@` context-only hunk patched `sample.py` (`return 1` -> `return 42`) on disk
   - Result: `ALL_7_SCENARIOS_E2E_VERIFIED_ON_REAL_ASTER_ACP_BINARY`

4. **Complete Native K Unit Test Suite (434/434 PASS)**:
   ```bash
   python3 scripts/kact/unit.py
   ```
   Result: `Compiled K tests passed 434` (0 failed, 0 skipped, 0 filtered out; evidence in `target/k-unit-vhearmci`).

5. **Post-macOS-Alias Follow-up & Workspace Checks (PASS)**:
   - `(cd k && "$K" lock --offline && "$K" test tests/shell_risk_test.k --build)` -> `9 passed; 0 failed` (including `/var/folders/...` alias against `/private/var/folders/...`)
   - `python3 scripts/kact/candidate.py smoke` -> built `target/k-candidates/darwin-arm64/run-daop5z60/aster-acp`, `Text transport passed`
   - 7-scenario E2E against `run-daop5z60/aster-acp` with un-resolved macOS `/var/folders/...` workspace path -> `MACOS_ALIAS_AND_ALL_7_SCENARIOS_PASSED`
   - `cargo fmt --all -- --check` -> PASS
   - `tests/workspace_dependencies.py` -> `Ran 5 tests ... OK`
   - `git diff --check` -> PASS

6. **K Formal Contract Verification & Rust `aster-acp` Gates (PASS)**:
   - `python3 scripts/kact/formal.py` -> `builtin.json`: `ok=true, smt_verified=286, counterexamples=0, failed=0, freeze_ok=true`; `certificate.json`: `ok=true, cert_verified=true` (stopped only at optional external TLA+ jar `target/aster-formal-tools/tla2tools-1.7.4.jar` not preinstalled on host)
   - `RUST_MIN_STACK=16777216 cargo test --locked -p aster-acp --lib` -> `test result: ok. 598 passed; 0 failed; 10 ignored` (note: default 2MB macOS debug thread stack overflows in pre-existing `rust-reference` `plan_replay_tests`)
   - `cargo clippy --locked -p aster-acp --all-targets --no-deps` -> `Finished` with 0 errors

## Explicitly Not Claimed
- Linux x86_64 `musl` cross-compilation and Windows native test execution were not run locally in this session (macOS `darwin-arm64` host only); CI release matrix should build and verify Linux/Windows targets.
- Live re-execution of Terminal-Bench 4.0 against `http://10.22.36.147:8000/v1` was not re-run because the shared local inference server was saturated by concurrent external benchmark containers (20s curl timeout); all 7 TB 4.0 failure modes were instead replayed deterministically against the freshly compiled `aster-acp` binary.
- No Git commit, branch, or tag was created.
