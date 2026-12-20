# Evidence: GitHub Open Issues (#391, #392, #393) Audit, Follow-Up Hardening, E2E & Formal Verification

- **Date**: 2026-12-20
- **Host**: macOS (`arm64`), pinned workspace Rust toolchain (`rustc 1.97.1`, `cargo 1.97.1`, `cargo --locked`), `Z3 5.3.3`, `libprotoc 36.2`, Python `3.13.18`
- **Repository Head**: `main` at `1f22bea553cb0df8f24e7cc09faab2174a80e3fe` (parent `6d93fed5933eb3d693f1e8cf0793c341c8d2fab3`)
- **Target Crates**: `aster-core 9.4.16`, `aster-acp 9.4.16`, `aster-effect`, `aster 0.5.19`, `aster-pager 9.1.4`, `aster-markdown 0.1.0`

## Open GitHub Issue Triage (`aster-ai-lab/aster`)

| Issue | Scope | Status on `origin/main` (`6d93fed59`/`1f22bea55`) | Local Audit & Follow-Up Hardening |
| --- | --- | --- | --- |
| **#391** `[Core][ACP]` Turn-0 auto-delegation triggers `verification` on empty workspace; subagent can mutate via `bash` | In scope | Primary fix landed in `6d93fed59` (empty-ledger guard, protocol strip, `Bash(@mutating)` on `Verification`/`CodeReview`) | Hardened Markdown-headed protocol stripping (`##`/`### Host execution protocol...`), added nested subshell (`bash -c` / `sh -c`) denial tests, Core E2E, BFS + production bisimulation, Z3 Proofs 1–2 |
| **#392** `[Core][ACP]` Completion Gate byproduct spin, fake `effect_digest` writes, missing ACP gate telemetry | In scope | Primary fix landed in `6d93fed59` (byproduct filter, `HOST_MAX_GATE_BINDS = 8`, `CompletionGateContinued` / `host_gate_bound`, anti-fake-digest prompt) | Verified with real Core E2E (byproducts vs tracked user `*.bak`, anti-fake-digest text, `CompletionGateContinued` wire schema), ACP unattended E2E, Z3 Proofs 3–4 |
| **#393** `[Core]` Repeated compactions lose modified file history & non-Git original baseline | In scope | Primary fix landed in `6d93fed59` + `1f22bea55` (`SessionCompact` file history + `baseline_snapshot` in `write`/`edit`) | Caught & fixed **4 real remaining defects** (below) including a TLA+ BFS counterexample on session-created files edited later; added `BaselineSnapshotContinuity.tla`, BFS + bisimulation, Z3 Proofs 5–6, and multi-tool + resume Core E2E |
| **#394** `[Desktop]` Permission-ask timeout exits silently without UI prompt/setting | Out of scope (Desktop UI in `apps/studio`) | ACP already supports `ASTER_PERMISSION_ASK_TIMEOUT_SECS` (`0` = no timeout, default `1800`s) in [permission_ask.rs](../../../../crates/code/acp/src/agent/permission_ask.rs) | Left untouched per Core/ACP/TUI scope |
| **TUI** | In scope | Zero open TUI GitHub issues (`#379` closed; R155–R162 layout/interaction hardening landed in `6d93fed59`) | Verified paired `aster` + `aster-acp` build, `cli_p0`, `aster-pager` (`10,783` unit + `279` E2E), `apps/aster` (`58` unit + `5` completions + `3` MCP), and `aster-markdown` (`547` unit) |

## Five Real Follow-Up Defects Caught & Fixed Locally

1. **#393 Defect A — `patch` / multi-file `patches` never captured baselines, and `write` append discarded `baseline_file`**:
   - Wired `baseline_snapshot::capture_first_edit_baseline` into single-file `patch` and multi-file `patches` in [patch.rs](../../../../crates/code/core/src/tools/builtin/patch.rs), projecting `"baseline_file"` in tool metadata.
   - Propagated `baseline_file` into `append_success_output` metadata in [write.rs](../../../../crates/code/core/src/tools/builtin/write.rs).
2. **#393 Defect B — Cold process restart broke `lookup_baseline_file` and nested Git subdirs were misclassified**:
   - Upgraded [baseline_snapshot.rs](../../../../crates/code/core/src/baseline_snapshot.rs) with ancestor `.git` detection (`is_git_workspace`), `register_session_workspace`, and disk-anchored `lookup_baseline_file_for_workspace(workspace, session_id, rel_path)`.
   - Registered workspace state roots on session open/resume in [fact_control.rs](../../../../crates/code/core/src/fact_control.rs) and [session_persistence.rs](../../../../crates/code/core/src/agent_api/session_persistence.rs).
3. **#393 Defect C — Manual `/compact` omitted `## Session file changes` and `baseline_file`**:
   - Exposed `fact_control::workspace_history_for_workspace` in [fact_control/compaction.rs](../../../../crates/code/core/src/fact_control/compaction.rs) and wired `attach_workspace_history_to_summary` in [session_compact.rs](../../../../crates/code/core/src/agent_api/session_compact.rs), establishing parity between manual `/compact` and automatic compaction across both `Llm` and `DeterministicSnapshot` modes.
4. **#393 Defect D — Session-created files edited later fabricated a pre-session `baseline_file` (caught by TLA+ BFS model checker)**:
   - Exhaustive BFS over [BaselineSnapshotContinuity.tla](../../../../specs/tla/BaselineSnapshotContinuity.tla) produced a concrete counterexample where a file created via `write` and later edited via `edit`/`write`/`patch` caused `capture_first_edit_baseline` to snapshot the model's own first draft as an immutable pre-session baseline.
   - Fixed in two layers:
     - Added `baseline_snapshot::record_created_file` (`<sha256>.created` sentinel excluded from `MAX_BASELINES_PER_SESSION`), called on new-file creation in [write.rs](../../../../crates/code/core/src/tools/builtin/write.rs) and checked in both `capture_first_edit_baseline` and `lookup_baseline_file_for_workspace`.
     - Guarded `baseline_file` projection in [fact_control/compaction.rs](../../../../crates/code/core/src/fact_control/compaction.rs) behind `before.is_some_and(|id| id.kind == ToolFileKind::File)`.
5. **#391 Defect E — Markdown-headed host protocol framing (`##`/`### Host execution protocol...`) & nested subshell regression coverage**:
   - Updated `routing_request` in [auto_delegation.rs](../../../../crates/code/core/src/agent/auto_delegation.rs) to strip Markdown `#` heading prefixes before checking `Host execution protocol` (with optional `:` or `(` suffix).
   - Added regression tests in [auto_delegation_tests.rs](../../../../crates/code/core/src/agent/auto_delegation_tests.rs) and nested subshell mutation cases (`bash -c`, `sh -c`) in [style_specialty.rs](../../../../crates/code/core/src/permissions/style_specialty.rs).

## End-to-End & Formal Verification Artifacts

- **Core E2E suite**: [issues_391_392_393_e2e.rs](../../../../crates/code/core/tests/issues_391_392_393_e2e.rs) (3 scenarios):
  1. `e2e_391_turn_zero_host_protocol_skips_verification_and_specialty_policy_blocks_mutating_bash`
  2. `e2e_392_byproducts_do_not_reopen_completion_gate_and_fake_digest_forbidden`
  3. `e2e_393_non_git_write_edit_patch_preserve_immutable_baselines_across_manual_compact_and_resume`
- **TLA+ specification**: [BaselineSnapshotContinuity.tla](../../../../specs/tla/BaselineSnapshotContinuity.tla) & [BaselineSnapshotContinuity.cfg](../../../../specs/tla/BaselineSnapshotContinuity.cfg) (4 safety invariants: `InvImmutableFirstEditBytes`, `InvGitAndUnsafeSkipped`, `InvPerSessionCapBounded`, `InvManualAndAutoSound`; complements `InitialRouting.tla`, `HostGateBudget.tla`, and `ReceiptHistory.tla` in [2026-12-19-core-routing-compaction](../2026-12-19-core-routing-compaction/OUTCOME.md)).
- **Executable BFS & production bisimulation**: [baseline_snapshot_formal_verification.rs](../../../../crates/code/core/src/baseline_snapshot_formal_verification.rs):
  - Exhaustive BFS over `BaselineSnapshotContinuity.tla` (`> 10,000` distinct states, `> 50,000` transitions, 0 violations).
  - Production bisimulation verifying `MAX_BASELINES_PER_SESSION = 64` cap, cold restart disk lookup, and session-created file exclusion.
  - Exhaustive 256-state BFS + production bisimulation of `InitialRouting.tla` against `TurnEngine::fact_auto_delegation_args`.
- **Z3 unbounded SMT-LIB2 proofs**: [issues_391_392_393_proofs.smt2](../../../../docs/formal/issues_391_392_393_proofs.smt2) (6/6 `unsat`) alongside [context_mode_proofs.smt2](../../../../docs/formal/context_mode_proofs.smt2) (7/7 `unsat`).

## Verification Commands & Observed Results

| Check | Command | Observed Result |
| --- | --- | --- |
| Workspace format | `cargo fmt --all -- --check` | Pass (`exit 0`) |
| Diff hygiene (`#391`–`#393` touched paths) | `git diff --check -- <15 paths>` | Pass (`exit 0`) |
| Z3 unbounded proofs (`#391`–`#393`) | `/opt/homebrew/bin/z3 docs/formal/issues_391_392_393_proofs.smt2` | Pass (`exit 0`; **6/6 `unsat`**) |
| Z3 unbounded proofs (`context-mode`) | `/opt/homebrew/bin/z3 docs/formal/context_mode_proofs.smt2` | Pass (`exit 0`; **7/7 `unsat`**) |
| Core formal BFS + production bisimulation | `cargo test --locked -p aster-core --lib -- baseline_snapshot::formal_verification:: --nocapture` | **3 passed, 0 failed, 0 ignored** (0.35s) |
| Core focused unit + formal suite (`#391`–`#393`) | `cargo test --locked -p aster-core --lib -- baseline_snapshot:: auto_delegation style_specialty:: porcelain::receipt_tests:: fact_control::receipts::tests:: tools::builtin::patch:: tools::builtin::write:: tools::builtin::edit:: harness_loop::tests:: agent_api::tests::compact::` | **327 passed, 0 failed, 0 ignored** |
| Core E2E (`#391`–`#393`) | `cargo test --locked -p aster-core --test issues_391_392_393_e2e` | **3 passed, 0 failed, 0 ignored** (2.03s) |
| Core E2E (`context-mode`) | `cargo test --locked -p aster-core --test context_mode_e2e` | **6 passed, 0 failed, 0 ignored** |
| Core wire protocol v1 | `cargo test --locked -p aster-core --test event_protocol_v1` | **10 passed, 0 failed, 0 ignored** |
| Core & ACP Clippy (`--all-targets`) | `cargo clippy --locked -p aster-core -p aster-acp --all-targets --no-deps` & `cargo clippy --locked -p aster-core --test issues_391_392_393_e2e --no-deps` | Pass (`exit 0`; **0 warnings** in new/modified code) |
| `aster-effect` compaction tail | `cargo test --locked -p aster-effect --lib compact_tail` | **7 passed, 0 failed, 0 ignored** |
| ACP unattended unit suite | `cargo test --locked -p aster-acp --lib unattended::tests:: -- --test-threads=1` | **15 passed, 0 failed, 0 ignored** |
| ACP unattended E2E (`#391` & `#392`) | `cargo test --locked -p aster-acp --test unattended_e2e -- turn_zero_host_checks unattended_prompt_binds --test-threads=1` | **2 passed, 0 failed, 0 ignored** |
| Paired CLI + ACP check & build | `CARGO_INCREMENTAL=0 cargo check --locked -p aster -p aster-pager --all-targets` & `cargo build --locked -p aster --bin aster -p aster-acp --bin aster-acp` | Pass (`exit 0`) |
| CLI paired P0 oracle E2E | `CARGO_INCREMENTAL=0 cargo test --locked -p aster --test cli_p0 -- --test-threads=1` | **1 passed, 0 failed, 0 ignored** (26.25s) |
| `apps/aster` unit & CLI tests | `cargo test --locked -p aster -- --test-threads=1` | Unit **58 passed**, `cli_completions` **5 passed**, `cli_mcp` **3 passed** (0 failed; `cli_p0` passed once paired `aster-acp` was rebuilt) |
| TUI `aster-pager` unit suite | `CARGO_INCREMENTAL=0 cargo test --locked -p aster-pager --lib -- --test-threads=1` | **10,783 passed, 0 failed, 4 ignored** (81.57s) |
| TUI `aster-pager` settings E2E | `CARGO_INCREMENTAL=0 cargo test --locked -p aster-pager --test settings_e2e -- --test-threads=1` | **279 passed, 0 failed, 0 ignored** (0.42s) |
| TUI `aster-markdown` unit suite | `cargo test --locked -p aster-markdown --lib` | **547 passed, 0 failed, 0 ignored** (1.12s) |
| Python workspace & release guards | Python `3.13.18` on `workspace_dependencies.py`, `line_endings.py`, `code_release_workflow.py`, `cli_release_workflow.py`, `release_governance.py` | **8/8 + 6/6 + 7/7 + 24/24 + 20/20 passed** (65/65 OK) |

## Live Real-Model Evaluation (`inkstone/deepseek-v4.1-flash-1214-3rd`)

Evaluated against live provider `~/.aster/config.acl` (`default_model = "inkstone/deepseek-v4.1-flash-1214-3rd"`, `temperature = 0.0`, `memory.llm_extraction = false`) via two opt-in (`#[ignore]`) real-model suites:

- **Core Live Suite**: [live_real_llm_eval.rs](../../../../crates/code/core/tests/live_real_llm_eval.rs) (`ASTER_CONFIG_FILE="$HOME/.aster/config.acl" cargo test --locked -p aster-core --test live_real_llm_eval -- --ignored --test-threads=1 --nocapture`) — **5 passed, 0 failed** (92.55s).
- **ACP Binary Live Suite**: [live_real_llm_acp_eval.rs](../../../../crates/code/acp/tests/live_real_llm_acp_eval.rs) (`ASTER_CONFIG_FILE="$HOME/.aster/config.acl" cargo test --locked -p aster-acp --test live_real_llm_acp_eval -- --ignored --test-threads=1 --nocapture`) — **2 passed, 0 failed** (29.80s, driving real compiled `target/debug/aster-acp` over stdio JSON-RPC).

### Real-Model Results — Issues #391, #392, #393 (Core + Live `aster-acp` Binary)

| Scenario | Surface | Result | Key Observed Real-Model Metrics |
| --- | --- | --- | --- |
| `#391-A` Turn-0 clean non-Git + Markdown `## Host execution protocol` | Core | **PASS** | `elapsed_ms=1505`, `turns=1`, `tools=[]`, `verifier_task_called=false`, `errors=[]` |
| `#391-B` `Bash(@mutating)` under read-only verification policy | Core | **PASS** | Read `calc.py` (`133742` recovered), mutating `bash` blocked pre-execution (`PermissionDenied(bash, policy_denied; execution_started=false)`), `ghost_exists=false` |
| `#392-A` Byproducts (`.FCBak`, `.FCBak1`, `.pyc`, `.DS_Store`, `.swp`, `~`) under `ContractEnforced` | Core | **PASS** | `elapsed_ms=6066`, `turns=2`, `tools=["write", "bash"]`, **`gate_cont=0`**, `fcbak=true`, `fcbak1=true` |
| `#392-B` User `settings.bak` under `ContractEnforced` + anti-fake-digest | Core | **PASS** | `elapsed_ms=3929`, `turns=2`, `tools=["write", "bash"]`, **`fabricated_digest=false`**, workspace entries `["settings.bak", ".aster"]` |
| `#393` Multi-tool (`edit`+`write`+`patch`+new file) → `/compact` #1 → cold `Agent` reopen → `/compact` #2 → post-compaction recovery | Core | **PASS** | Turn 2 (`4921ms`, `tools=["read", "read", "read"]`, `read_baseline=true`) recovered **3/3** exact pre-session tokens (`ORIG_ALPHA_7F3A`, `ORIG_BETA_9C2D`, `ORIG_GAMMA_4E8B`); `src/brand_new.py` had no fabricated `baseline_file` |
| `#391+#392` Unattended `aster-acp --unattended --result-file` | Live `aster-acp` binary | **PASS** | `stop=EndTurn`, `elapsed_ms=18470`, `tools=["ls", "write", "bash", "ls", "read", "ls"]`, `verifier_task_calls=0`, **`hostGateBindCount=0`**, **`gateContinuationCount=0`**, `fcbak=true`, `fcbak1=true` |
| `#393 + Context-Mode` Live `aster/compact_conversation` RPC | Live `aster-acp` binary | **PASS** | Invalid `mode="llm"+snapshotMaxBytes` refused fail-closed; `deterministic_snapshot` compacted in **`24 ms`** (0 LLM calls); post-compaction Turn 2 (`3502ms`) recovered exact pre-session **`ACP_ORIG_94D1`** |

### Post-Optimization Real-Model A/B Benchmarks (N = 3 Consecutive Trials Each)

Two empirical optimizations + two real-model-discovered production bugs were fixed and re-benchmarked across 3 consecutive trials each on `inkstone/deepseek-v4.1-flash-1214-3rd`:

1. **F1 Optimization**: Sharpened `intent` schema descriptions + added concrete `intent` examples in [bash.rs](../../../../crates/code/core/src/tools/builtin/bash.rs) and [web_fetch.rs](../../../../crates/code/core/src/tools/builtin/web_fetch.rs), plus actionable `>4KB` guidance in [repository_tool_contract.md](../../../../crates/code/core/prompts/common/repository_tool_contract.md) and [repository_tool_contract_readonly.md](../../../../crates/code/core/prompts/common/repository_tool_contract_readonly.md).
2. **F2 Optimization + 2 Real Production Bug Fixes**:
   - **Bug 1 (Manual/Auto Deterministic Compaction Blindness)**: Manual `/compact` in [session_compact.rs](../../../../crates/code/core/src/agent_api/session_compact.rs) previously fed text-flattened `compaction_transcript_from_facts` to `compact_messages_deterministic`, losing all typed `ToolUse`/`ToolResult` blocks; switched both manual `/compact` and auto-compaction ([fact_control/compaction.rs](../../../../crates/code/core/src/fact_control/compaction.rs), [compaction.rs](../../../../crates/code/core/src/compaction.rs)) to typed `checkpoint_messages_from_facts(&facts, None)`.
   - **Bug 2 (Aster Stream-Envelope Masking Terminal Errors)**: `concise_error_summary` in [snapshot.rs](../../../../crates/code/core/src/compaction/snapshot.rs) now strips Aster's own `Tool exit code: N` / `Captured stdout (...):` / `Captured stderr (...):` envelope lines and artifact URI footers so `(exit N) <first payload line> ... <last payload line>` preserves real traceback terminal exceptions (`AssertionError: tax_rate_mismatch_8842`), and mechanically captures bounded first + latest user request excerpts into Tier 1 (`## Focus`).

#### Context-Mode F1 (~91 KB `bash` Log Diagnosis — 3-Trial Mean)

| Arm | Organic `intent` Hit Rate | Inline Tool Output Bytes (Mean) | Total Tokens (Mean) | LLM Turns (Mean) | Wall Time (Mean) | Accuracy |
| --- | --- | --- | --- | --- | --- | --- |
| **Arm A** (Control, no `intent`) | `0/3` | `16,897 B` | `39,049 tok` | `3.67` | `6,780 ms` | **3/3** |
| **Arm B (Before Opt)** (Neutral prompt, N=2) | `1/2` (`50%`) | `11,998 B` | `35,550 tok` | `4.00` | `8,804 ms` | **3/3** |
| **Arm B (After Opt)** (Neutral prompt, N=3) | **`3/3` (`100%`, all `bm25`, `~87.2 KB` saved)** | **`4,007 B` (-76.3%)** | **`18,692 tok` (-52.1%)** | **`2.67` (-1.0 turn)** | **`5,459 ms` (-19.5%)** | **3/3** |
| **Arm C** (Explicit `intent`, N=3) | `3/3` (`bm25`) | `3,654 B` (-78.4%) | `23,655 tok` (-39.4%) | `3.33` | `6,365 ms` | **3/3** |

#### Context-Mode F2 (`Llm` vs `DeterministicSnapshot` — 3-Trial Mean, Total Cost = Compaction + Turn 2)

| Arm | Compaction Latency (Mean) | Compaction Tokens (Mean) | Inline `(err, needle)` in Summary | Total End-to-End Tokens (Compact + T2, Mean) | Total Wall Time (Compact + T2, Mean) | Accuracy |
| --- | --- | --- | --- | --- | --- | --- |
| **Arm A** (`CompactionModeV1::Llm`, N=3) | `3,810 ms` | `4,306 tok` | `3/3` `(true, true)` | `14,314 tok` (`11,204` / `19,412` / `12,327`) | `8,067 ms` | **3/3** |
| **Arm B (Before Fix)** (`DeterministicSnapshot`, N=1) | `12 ms` | `0 tok` | `(false, true)` | `14,019 tok` (+16.6% vs paired `Llm` `12,026`) | `6,835 ms` | **3/3** |
| **Arm B (After Fix)** (`DeterministicSnapshot`, N=3) | **`10 ms` (381x faster)** | **`0 tok` (-100%)** | **`3/3` `(true, true)`** | **`12,142 tok` (-15.2% vs `Llm`!)** (`7,050` / `15,271` / `14,105`) | **`3,759 ms` (-53.4% vs `Llm`!)** | **3/3** |

*Hermetic verification after optimizations*: `cargo fmt -p aster-core -- --check` (`exit 0`), `git diff --check` (`exit 0`), `compaction::snapshot::` (**9/9 passed**, including BFS + production bisimulation + new envelope-stripping & user-request test), `context_mode_e2e` (**6/6 passed**), `issues_391_392_393_e2e` (**3/3 passed**), `aster-core` lib warnings unchanged at baseline `14` (0 new warnings).

### Multi-Provider Probe Status (`~/.aster/config.acl`)

- `inkstone/deepseek-v4.1-flash-1214-3rd`: **active & passed 7/7 live evaluations (5 Core + 2 ACP binary)**.
- `glm-01/glm-5.4` (Anthropic protocol): blocked by provider HTTP `429` (`1113`: insufficient balance/resource package).
- `deepseek/deepseek-flash`: blocked by provider HTTP `402` (`insufficient_balance_error`).
- `kimi-01/k3.1-pro` & `kimi-02/k3.1-pro`: blocked by provider HTTP `403` (`permission_denied_error`, Kimi Code subscription inactive).

## Upstream GitHub Actions Status (`1f22bea55` on `origin/main`)

- `Qualify aster` (`50584838039`): `completed` / `success`
- `Qualify aster-cli` (`50584838003`): `completed` / `success`
- `Cross-platform text` (`50584838016`, `50590335964`, `50590336061`): `completed` / `success`
- `Rust` (`50584838010`), `Release aster-cli` (`50590336049`), `Release aster-acp` (`50590335965`): still `in_progress` at time of check.

## Explicitly Not Claimed

- **No JVM TLC execution in this session**: `/Users/roylin/.cache/model-check-design/tla2tools-1.7.4.jar` is present, but no local JDK runtime (`java`) was found on this host; `BaselineSnapshotContinuity.tla` and `InitialRouting.tla` were exhaustively verified by Rust BFS + production bisimulation plus Z3 `5.3.3` unbounded proofs (`InitialRouting.tla`, `HostGateBudget.tla`, and `ReceiptHistory.tla` were previously checked with Temurin 21 TLC 1.7.4 in `6d93fed59`).
- **macOS `arm64` host only**: Native Linux and Windows execution were not run locally; cross-platform qualification is delegated to GitHub Actions.
- **No commit, push, tag, or GitHub issue closure performed**: Per `AGENTS.md` (and `#388`/`#389` release closure discipline), no Git branch or worktree was created, no commit/push was made, and GitHub issues `#391`–`#393` were not commented on or closed without explicit user confirmation.
- **Issue `#394` (`[Desktop]`) untouched**: Desktop confirmation-timeout UI/settings live in `apps/studio` and are outside Core/ACP/TUI scope.
- **Unrelated dirty workspace changes preserved**: Existing local edits in `apps/desktop`, `packages/office`, and our prior `context-mode` Phase 1 & 2 work remain intact on `main`.
- **Single funded live model family**: Live evaluations executed on `inkstone/deepseek-v4.1-flash-1214-3rd`; `glm-01/glm-5.4`, `deepseek/deepseek-flash`, and `kimi-01/02` failed provider billing/entitlement checks (HTTP 429/402/403), so cross-vendor generalization beyond DeepSeek Flash 1214 is not claimed.
