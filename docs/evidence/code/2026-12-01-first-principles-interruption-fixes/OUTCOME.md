# Aster Premature Interruption & Goal Self-Lockout — First-Principles Root-Cause Fixes

Date: 2026-12-01
Host: macOS (`aarch64-apple-darwin`), `rustc 1.97.1 (8bab26f4f 2026-07-14)`, `cargo 1.97.1 (c980f4866 2026-06-30)`
Branch / Base: `main` (`bd5d522c4`)

## Problem Statement

Forensic inspection of failed production Aster sessions (`be58aa58-47f8-480d-83bc-f266cafd9254`, `06aad2c0-…`, `468e84cc-…`) uncovered five compounding architectural root causes that made Aster repeatedly interrupt, lock itself out of recovery, misattribute concurrent writes, or hit spurious per-session caps:

1. **Split-brain mutation ledger across `/goal` slices (`evaluate_goal_step_evidence` vs `surface.ledger`)**:
   `evaluate_goal_step_evidence` replayed tool receipts only from `&facts[start..]` while `surface.ledger` (via `replay_unsettled_mutations_from_facts`) inherited prior unsettled mutations across slices. A verification report bound to `surface.ledger.digest()` therefore mismatched `evaluate_goal_step_evidence`'s local ledger digest, rejecting valid verification of inherited edits on recovery slices.
2. **Spurious `goal.evidence_stale`, slice settlement deadlock, & permanent stale-identity lockout**:
   - `turn_outcome.rs` bailed with `goal.evidence_stale` whenever `!ledger.observes_current_workspace(...)` on any goal run even when no verification judgment had been accepted (`!judged`), aborting read-only or unjudged turns with a misleading staleness error.
   - `goal_control/facts/settle.rs` (`prepare_settlement` / `reconcile_open_slice`) and `goal_control/facts/wait.rs` (`slice_unsettled`) checked `has_unsettled_effects` (which is true whenever *any* unverified mutation exists, even when every tool receipt is cleanly settled). Any mutating slice that hit a completion/verification gate refused to close as `Interrupted` and deadlocked `/goal resume` in `Reconcile` forever.
   - When an already-ledgered unsettled file drifted externally *before* a recovery tool ran and stayed at that exact identity through tool completion, the ledger kept the stale pre-drift `after` identity forever, locking out subsequent fresh verification with `goal.evidence_stale`.
3. **Non-Git build/cache noise & outer-watch misattribution on synchronous native read-only specialty subagents**:
   - Non-Git `porcelain::Watch` (`index_files_within`) scanned build/cache directories (`__pycache__`, `CACHEDIR.TAG` directories, Cargo `target/`), turning compilation artifacts into hundreds of false workspace mutations.
   - Foreground `task` invocations for native read-only specialty subagents (`plan`, `explore`, `verification`, `review`) held an outer `porcelain::Watch` across 143s+ LLM waits, attributing unrelated concurrent user/external workspace edits to the read-only subagent, tainting the ledger, and invalidating its `verification_report`.
4. **Session-scoped `ask_user` cap leaking across turns**:
   `ask_user` / `ask_user_form` / `CappedCompletion` keyed the 3-question cap by `session_id` (and `fact_control.rs` never propagated `run_id` onto `ToolContext`), never resetting or cleaning up per run. After 3 questions in an earlier turn, every later turn in the same session hit the cap immediately.
5. **Missing upfront verification contract & multi-step horizon in goal run briefs**:
   `render_run_context` omitted concise upfront verification expectations (workspace verification command or synchronous `verification` subagent with structured `status`/`verdict`) and bounded upcoming step context, causing models to burn turns discovering completion requirements via gate rejections.

## Root-Cause Changes Implemented

### Pillar 1 — Align `evaluate_goal_step_evidence` Ledger With Prior Unsettled Mutations
- **`crates/code/core/src/fact_control/goal_evidence.rs`**:
  - Folded `prior_debt = receipts::fold_debt(&facts[..start])` before replaying `&facts[start..]`.
  - Failed closed with `UnsettledEffects` if `prior_debt.integrity_invalid || !prior_debt.unresolved.is_empty()`.
  - Replayed `prior_debt`'s `projection_order` + unseen paths into `ledger` (matching `replay_unsettled_mutations_from_facts`), while keeping slice admission checks, verification reports, and judge observations strictly scoped to `&facts[start..]` so prior-run verification reports are never silently inherited.
- **`crates/code/core/src/fact_control/goal_evidence/tests.rs`**:
  - Added 4-case hermetic test `evaluate_goal_step_evidence_aligns_ledger_with_prior_unsettled_mutations` proving: (a) recovery slice verifies inherited prior-slice edits, (b) prior-slice verification reports are NOT inherited across slices, (c) prior unresolved `NeverReplay` tool effects still fail closed with `UnsettledEffects`, and (d) clean slices remain unaffected.

### Pillar 2 — Fix `goal.evidence_stale`, Slice Settlement Deadlock, & Pre-Start Drift Recovery
- **`crates/code/core/src/agent_api/conversation_runtime/turn_outcome.rs` & `crates/code/core/src/agent_api/conversation_runtime/owned_worker.rs`**:
  - Replaced bare `goal_attestation: Option<GoalAttestation>` with typed `GoalGateContext { attestation, judged }` where `judged = !fresh.is_empty() || accepted_step.is_some()`.
  - Triggered `goal.evidence_stale` only when `goal.judged && !ledger.observes_current_workspace(...)`, while preserving `strict_goal = true` (`CompletionPolicy::ContractEnforced`) and disabling background deferral on all goal runs.
- **`crates/code/core/src/fact_control/turn_facts.rs`, `crates/code/core/src/fact_control.rs`, `crates/code/core/src/goal_control/facts/settle.rs`, `crates/code/core/src/goal_control/facts/wait.rs`**:
  - Added `has_unknown_tool_outcomes(facts)` (`debt.integrity_invalid || !debt.unresolved.is_empty()`).
  - Updated `settle.rs` (`prepare_settlement`, `reconcile_open_slice`) and `wait.rs` (`slice_unsettled`) to gate slice settlement on `has_unknown_tool_outcomes(facts)` rather than `has_unsettled_effects(facts)`, allowing cleanly settled mutating slices to close as `Interrupted` and advance on `/goal resume`.
  - Kept `has_unsettled_effects` unchanged in `goal_control/facts/complete.rs` and all step/goal completion gates so unverified mutations still cannot complete a step or goal.
- **`crates/code/core/src/harness_loop.rs` & `crates/code/core/src/fact_control/receipts.rs`**:
  - Added `MutationLedger::observed_identities()`, `observe_drifted_ledger_identities`, and `append_stable_pre_start_drift`.
  - When an already-ledgered unsettled path drifted *before* a non-read-only tool started and remained at that exact identical on-disk identity through tool finish, durably append `ToolPathChangeV1 { path, before: Some(id), after: id }` into `effects.changes` (respecting canonical bounds and validation). This advances `ledger.digest()` (invalidating older reports) and lets a fresh verification run re-verify the current workspace cleanly without permanent `goal.evidence_stale` lockout, while post-verification drift continues to fail closed.
- **`crates/code/core/src/agent_api/goal_facade/tests/execution/settlement.rs`**:
  - Added 3 full multi-run `AgentSession` E2E tests:
    - `mutating_slice_gate_failure_settles_interrupted_and_recovery_slice_verifies_inherited_and_drifted_edits`
    - `post_verification_drift_still_fails_closed_after_pre_start_drift_recovery`
    - `goal_step_verification_subagent_accepts_despite_concurrent_external_edit`
- **`crates/code/acp/src/agent/goal_tests.rs`**:
  - Added Case C to `goal_resume_reconciles_clean_orphan_slice_and_fails_closed_on_unsettled_tool` proving `/goal resume` reconciles settled mutating orphan slices cleanly (`GoalTickDecisionV1::Advance`) while still failing closed on unsettled `NeverReplay` `tool.prepared`.

### Pillar 3 — Non-Git Cache/Build Exclusion & Causal Child Effects for Native Read-Only Subagents
- **`crates/code/core/src/porcelain.rs` & `crates/code/core/src/porcelain/receipt_tests.rs`**:
  - Updated `index_files_within` to skip `__pycache__`, directories containing `CACHEDIR.TAG`, and Cargo `target/` directories structurally verified by sibling `Cargo.toml` or `.rustc_info.json` inside `target/` (ordinary non-Cargo `target/` directories remain tracked).
  - Added `nongit_watch_skips_cargo_target_and_cache_dirs_while_tracking_plain_target_and_source`.
- **`crates/code/core/src/tools/types.rs`, `crates/code/core/src/fact_control/turn_facts.rs`, `crates/code/core/src/fact_control/receipts.rs`, `crates/code/core/src/tools/task.rs`, `crates/code/core/src/tools/task/parallel_execution.rs`, `crates/code/core/src/tools/task/parallel_task.rs`**:
  - Added private non-model-writable `ToolContext::delegated_child_effects` channel and `Tool::delegates_causal_child_effects(&self, args)`.
  - Added `collect_child_effects_from_log` and `merge_child_effect_observations` aggregating causal `ToolPathChangeV1`s and uncertainty directly from the child's durable fact log.
  - Tracked `abandoned_task_ids` in `ParallelTaskRun` so abandoned non-`plan` branches fail closed as `Incomplete`.
  - For synchronous foreground native read-only specialty subagents (`plan`, `explore`, `verification`, `review`), skipped the outer `porcelain::Watch` across LLM waits and reported causal child effects instead, while keeping the outer watch for custom/mutating/background subagents.
- **`crates/code/core/src/tools/task/tests/claim_loan.rs`**:
  - Added `native_verifier_ignores_concurrent_external_edits_and_catches_real_verifier_writes` covering single and parallel fan-out concurrent external edits, timed-out verifier fail-closed handling, and an adversarial mutating verifier (`bash` write) whose mutation is caught causally and whose `verification_report` is rejected.

### Pillar 4 — Per-Run `ask_user` Cap Scoping & RAII Cleanup
- **`crates/code/core/src/ask_user.rs`**:
  - Added `pub fn release_run(run_id: &str)` with poison-safe lock recovery.
- **`crates/code/core/src/fact_control.rs`, `crates/code/core/src/agent_api/conversation_runtime/owned_worker.rs`, `crates/code/core/src/agent_api/conversation_runtime/child_run.rs`**:
  - Propagated `run_id` onto `ToolContext` when unset, passed per-run `ask_user_run_id` into `CappedCompletion`, and added RAII `Drop` guards calling `ask_user::release_run` on run exit.
- **`crates/code/core/src/tools/builtin/ask_user.rs`, `crates/code/core/src/tools/builtin/ask_user_form.rs`, `crates/code/core/src/agent/tool_completion_runtime.rs`**:
  - Keyed `ask_user::begin` / `begin_on_channel` / `admit_surface_form` by `ctx.run_id().unwrap_or(session_id)` while keeping `session_id` for `thread_for_session` and `effect_log_dir`.
  - Added unit test `ask_user_cap_is_scoped_per_run_not_per_session` (`tools/builtin/ask_user.rs`) and 2-run `AgentSession` E2E test `sequential_runs_in_the_same_session_each_receive_a_fresh_question_budget` (`agent_api/tests/fact_log/confirmation_snapshot.rs`).

### Pillar 5 — Upfront Goal Step Verification Contract & Bounded `upcoming_steps`
- **`crates/code/core/src/goal_control/facts/run.rs` & `crates/code/core/src/goal_control/facts/run/tests.rs`**:
  - Added concise verification guidance (workspace verification command or synchronous `verification` subagent with structured `status`/`verdict`) and bounded `upcoming_steps` (up to 4 upcoming steps, omitted on the final step) in `render_run_context`.
  - Extended `run_brief_preserves_full_goal_and_step_beyond_legacy_limits`.

## Verification Commands & Observed Results

| Command | Result |
| --- | --- |
| `cargo fmt -p aster-core -- --check && cargo fmt -p aster-acp -- --check` | **Passed** (0 formatting diffs) |
| `git diff --check -- <27 modified files>` | **Passed** (0 whitespace/conflict issues) |
| `cargo test --locked -p aster-core --lib -- <targeted 203-test suite: goal_evidence, fact_log_question_cap, porcelain::receipt_tests, tools::task::tests::claim_loan + WritingLlmClient, goal_facade settlement/attestation/evidence/acceptance/completion/control/automatic, ask_user, confirmation_snapshot, goal_control::facts, harness_loop::tests, tool_completion_runtime>` | **203 passed, 0 failed** (25.58s) |
| `cargo test --locked -p aster-core --lib -- fact_control::receipts::tests` (run with `agent_api::tests::durable_engineering`) | **128 passed, 0 failed** in `fact_control::receipts::tests` (5/6 passed in `durable_engineering`; 1 pre-existing failure noted below) |
| `cargo test --locked -p aster-acp --lib -- agent::goal_tests` | **23 passed, 0 failed**, 2 ignored (3.60s) |
| `cargo test --locked -p aster-acp --test goal_resilience_e2e` (real compiled `aster-acp` binary over ACP stdio + HTTP/SSE mock) | **4 passed, 0 failed** (4.09s) |
| `cargo test --locked -p aster-acp --test unattended_e2e` (real compiled `aster-acp --unattended --goal-continuation` binary) | **35 passed, 0 failed** (12.23s) |
| `cargo clippy --locked -p aster-core -p aster-acp --all-targets --no-deps` | **Passed** (0 warnings in any of the 27 modified files; pre-existing warnings exist only in untouched code) |
| `cargo build --locked --bin aster --bin aster-acp` | **Passed** (`./target/debug/aster --version` -> `aster 0.4.6 (bd5d522c48cd)`, `./target/debug/aster-acp --version` -> `9.3.6`) |
| `cargo test --locked -p aster-acp --test v912_seam` (real compiled `aster-acp` binary over ACP stdio) | **13 passed, 0 failed**, 1 ignored (9.06s) |

### Live Real-Model End-to-End Verification (`target/debug/aster` + `target/debug/aster-acp` + `../config.acl` + `kimi-01/k3.1-pro`)

All three scenarios ran against freshly built `./target/debug/aster` paired with `ASTER_ACP_AGENT_BIN=./target/debug/aster-acp`, `ASTER_CONFIG=/Volumes/GXF-Q-8T/config.acl`, `ASTER_DEFAULT_MODEL=kimi-01/k3.1-pro`, `-m kimi-01/k3.1-pro`, `--yolo`, and isolated `ASTER_HOME` / temporary workspaces (cleaned after audit):

| Scenario | Result | Observed Facts & Independent Verification |
| --- | --- | --- |
| **Live 1 — Non-Git Cargo `/goal` multi-slice fix & verification** (bugs in `median` + `trim_outliers` + new `pub fn mean` + `cargo test`) | **Passed** (`exit=0`, `416s`) | Independent `cargo test`: **4 passed, 0 failed** (from baseline `0 passed, 2 failed`). Non-Git `ws1/target/` generated **392** build files with **0 `target/` leaks** into `fact.log`. Automatically continued across 2 slices (`aster.goal.slice.admitted: 2`, `aster.goal.slice.settled: 2`), ran `task(verification)` (`changes=[]`), and landed `aster.goal.step.accepted` + `aster.goal.completed`. **0** `goal.evidence_stale` / `tool_effect_unresolved`. |
| **Live 2 — Concurrent external writes + `/goal` synchronous `verification` subagent** (`tax.py` bug fix while background loop modified `external_notes.txt` every 1.5s) | **Passed** (`exit=0`, `205s`) | Independent `python3 -m unittest`: **1 passed, 0 failed** (`OK`). **136** concurrent external edits landed on `external_notes.txt` during the run; `fact.log` confirmed `edit` mutated only `tax.py`, `task(verification)` ran `python3 -m unittest` with `changes=[]` (0 misattributed external edits), and landed `turn.complete(verified)` + `aster.goal.step.accepted` + `aster.goal.completed`. **0** `goal.evidence_stale` / `tool_effect_unresolved`. |
| **Live 3 — Same-session `--resume` + external file edit between turns + `/goal`** (Turn 1 edited `discount.py` unverified; external edit appended to `discount.py`; Turn 2 resumed session ID and ran `/goal` to add 50% test & verify) | **Passed** (`Turn 1 exit=0`, `Turn 2 exit=0`, `108s`) | Independent `python3 -m unittest`: **2 passed, 0 failed** (`OK`). Turn 1 settled cleanly as `turn.complete(unverified)`; Turn 2 resumed seamlessly under `/goal`, added `test_50_percent_discount`, verified via `python3 -m unittest`, and landed `turn.complete(verified)` + `aster.goal.step.accepted` + `aster.goal.completed`. **0** `goal.evidence_stale` / `tool_effect_unresolved`. |

> Side observation (non-blocking, outside task scope): in Live 1 & Live 2, `kimi-01/k3.1-pro` first called `task` with a single top-level `{agent, ...}` object before retrying with `{tasks: [{agent, ...}]}`; the schema validation failure settled cleanly as `Failed` (`changes=[]`) without poisoning the session.

### Pre-Existing Failures & Diffs Observed (Unrelated to This Change)
- `agent_api::goal_facade::tests::execution::settlement::a_stopped_owner_at_each_barrier_reconciles_without_replay_or_new_usage` (`settlement.rs:272`) and `agent_api::tests::durable_engineering::combined_unknown_receipt_stays_unknown_without_effect` (`durable_engineering.rs:685`): both assert `has_unsettled_effects` is true on a truncated `ReplaySafe` read-only `tool.prepared`, pre-existing since commit `3c70dff6d` (`&& value.recovery != ToolRecoveryPolicy::ReplaySafe`).
- `agent_api::goal_facade::tests::execution::deadline::tool::automatic_deadline_retires_a_stalled_tool_and_keeps_the_session_available` (`deadline/tool.rs:104`): pre-existing since commit `d2bd04af4`, which raised tool cancellation settle grace from `500ms` to `6s` while the test waits `deadline + 1.5s`.
- `cargo fmt --all -- --check`: reports pre-existing formatting diffs solely in unrelated `crates/terminal/crates/codegen/aster-pager` (touched by other in-flight work in the checkout).

## Adversarial Review Findings

1. **`goal_control/facts/wait.rs::slice_unsettled` parity gap**: Caught by our new multi-run `AgentSession` E2E test (`mutating_slice_gate_failure_settles_interrupted_and_recovery_slice_verifies_inherited_and_drifted_edits`). Even after fixing `settle.rs`, `preview_goal_tick` still returned `GoalTickDecisionV1::Reconcile` because `wait.rs:30` still gated on `has_unsettled_effects`. Fixed to `has_unknown_tool_outcomes(facts)` and verified in both `aster-core` and `aster-acp` `goal_tests`.
2. **Production panic hygiene audit**: Diff audit identified 4 `.expect()` calls initially added in `ask_user.rs`, `tools/task.rs`, and `tools/task/parallel_task.rs`. Replaced with poison-recovering locks and explicit `match` arms; final diff audit confirmed **0 `.unwrap()` / `.expect()` / `unsafe`** in all modified production code.
3. **Fail-closed boundary proofs**:
   - **Late post-verification drift**: `post_verification_drift_still_fails_closed_after_pre_start_drift_recovery` proves modifying a file *after* verification passes still fails closed with `goal.evidence_stale`.
   - **Mutating native verifier subagent**: `native_verifier_ignores_concurrent_external_edits_and_catches_real_verifier_writes` proves a `verification` subagent that writes to disk via `bash` has its mutation captured from its durable child fact log and its `verification_report` rejected, while concurrent external writes are ignored.
   - **Plain non-Cargo `target/` directory**: `nongit_watch_skips_cargo_target_and_cache_dirs_while_tracking_plain_target_and_source` proves a regular `target/` directory without Cargo or `CACHEDIR.TAG` markers remains tracked.
   - **No cross-slice verification inheritance**: `evaluate_goal_step_evidence_aligns_ledger_with_prior_unsettled_mutations` proves prior-slice verification reports never satisfy a new slice's evidence gate.

## Explicitly Not Claimed

- Did **not** run the full 6,188-test `aster-core` suite or interactive PTY TUI suites (`shipped_tui_e2e`, `long_horizon_rust_stdio`); verification covered all affected `aster-core` / `aster-acp` modules, 3 hermetic real-binary `aster-acp` E2E suites (`goal_resilience_e2e`, `unattended_e2e`, `v912_seam`), and 3 live `kimi-01/k3.1-pro` headless CLI E2E runs (`target/debug/aster` + `target/debug/aster-acp`).
- Did **not** replay the user's real production session `be58aa58-47f8-480d-83bc-f266cafd9254` against live production files (its multi-slice interrupted-mutation + pre-start drift recovery chain was reproduced hermetically in `settlement.rs` and verified via isolated live `kimi-01/k3.1-pro` runs).
- Did **not** verify native Windows or Linux runtime behavior on this macOS `aarch64-apple-darwin` host (only portable Rust paths and macOS execution were exercised).
- Did **not** run `python3 tests/workspace_dependencies.py` on Python 3.11+ (system `python3` lacks `tomllib`); no `Cargo.toml` or `Cargo.lock` files were modified by this change.
- Did **not** install built binaries (`target/debug/aster`, `target/debug/aster-acp`) into system paths, modify pre-existing unrelated dirty files in the checkout, or create commits.
