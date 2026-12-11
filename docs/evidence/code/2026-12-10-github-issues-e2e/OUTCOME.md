# 2026-12-10 / 2026-12-11 GitHub Issues, TUI Rendering & First-Principles Session-Lock Release Acceptance

## Scope & Source Commits

- **Parent repository (`aster-ai-lab/aster`, branch `main`)**:
  - `90cdaa0b5` — `#369` musl QuickJS `-fno-sanitize=undefined` + `check_no_ubsan` guards, `#370` `/fork` after refused `bash` confirmation, `#360` Run-scoped `FactHostEventBridge` + `AgentEventBarrier`, `#372` `budget_exceeded` refusal-stall fix, `parallel_task` settlement grace + abandonment scoping, Aster TUI `Read` gutter / 4-side padding / `Thought` separator fixes, `apps/studio` gitlink bump to `734ad6260`.
  - `23c3f51eb7cc1c9608e8909e4fa77611de6865ae` — `aster-acp` `Read` preview truncation test fix + `aster-acp-v9.4.4` (published, immutable).
  - `785104a673736ecc86e1fddbe8dbe6d6c6b37c0a` — First-principles session-lock root-cause fix + `aster-pager` collapsed `Execute` right inner padding + Core/ACP `9.4.5` & Aster CLI `0.5.6`:
    - Cooperative `CancellationToken` checks in `porcelain::Watch::start_cancellable` / `RunWatch::start_cancellable` (`spawn_blocking` non-Git walk aborts in <2ms on cancel; O(1) short-circuit on incomplete/budgeted pre-images).
    - One-shot `Arc<Watch>` sharing from `fact_control/receipts.rs` into `bash` `CommandSpan::begin_for_context` (eliminating 5× redundant non-Git walks -> 1 cancellable walk and duplicate `git status` calls), stripped across nested `ScopedToolInvoker` calls.
    - Pre-spawn cancelled `bash` fast-settlement (`command_started: false`, zero walk, zero spawn) + `!never_started` guard in `receipts.rs`.
    - Strictly monotonic Core/ACP cancellation settlement ladder: `PROCESS_SETTLEMENT_MS` (3s) < `GIT_QUERY_TIMEOUT` (5s) < `DEFAULT_SCOPE_CLOSE_TIMEOUT` (6s) < `parallel_execution::SETTLEMENT_GRACE` (6.5s) < `TOOL_CANCELLATION_SETTLE_GRACE` (7s) < queued `outer_grace` (7.25s) < `executor_tools` cancel grace (7.5s, fixed from 5s inversion) < `RUN_CANCEL_GRACE` (8s) < ACP `CANCEL_SETTLE_GRACE` (10s) < `STDIO_CLOSE_TIMEOUT` (12s) < `SIDECAR_CLOSE_GRACE` (15s).
    - Background cancelled `observe_budget` raised `500ms -> 1,200ms` (strictly below `BG_GRACE` 2s) with cancellable `CommandSpan::begin_cancellable`.
    - Windows curl compatibility honors exact `timeout_ms.max(1)` and propagates typed `ToolErrorKind::{Timeout, Cancelled}` into `OwnedProcessTermination` so `LocalWorkspaceBackend::owns_command_deadline()` returns `true` on all platforms.
- **Studio submodule (`aster-ai-lab/studio`, branch `main`)**:
  - `734ad62601cb884db0f9361259ecf0665ae5cd5a` — `studio#11` (auto-initialize workspace `.aster/` and personal materials root before refreshing personal library) and `studio#12` (bundled assistant presets catalog readiness across platforms).

## Published Releases & Digests

- **`aster-acp-v9.4.5`** (`785104a673736ecc86e1fddbe8dbe6d6c6b37c0a`, Workflow Run `48613170914`, `--latest=false`):
  - `aster-acp-v9.4.5-macos.tar.gz`: `sha256:0a8a6437c8674383b7c163b603efcb42a0c039f0c8fea4939b5f344c8a3219df`
  - `aster-acp-v9.4.5-linux.tar.gz`: `sha256:865cc02362e03186a7ccff4a676da27beeaaddf9c23c2db4eb7704b5aa41db3c`
  - `aster-acp-v9.4.5-linux-musl.tar.gz`: `sha256:2c6d3c50941b67d49b83d44f1fcf753c70f630c2520f071768dc9a6478a357b3`
  - `aster-acp-v9.4.5-linux-musl-arm64.tar.gz`: `sha256:383057613ebce3b5c9eb5c2508e4fbf571fc8c7502f1f01240b3ba8e60a19ae5`
  - `aster-acp-v9.4.5-windows.zip`: `sha256:2b85b9b91235768bec2ad70ca6316be5c262aa4fb51d40cbed4e03048d59c21b`
- **`aster-cli-v0.5.6`** (`785104a673736ecc86e1fddbe8dbe6d6c6b37c0a`, Workflow Run `48613172766`, Channel Run `48626951042`, `--latest=false`):
  - Shared `BUILD_ID` prefix: `aster-cli-pair-v1:14f10f8d54b83b98e98cc390a5a7788fa1b0eed2:<target>`
  - `aster-cli-v0.5.6-macos.tar.gz`: `sha256:d96c72408f790e852d45187c6e9712dc54d357067cdb6283cfbbfbfb4c814df6`
  - `aster-cli-v0.5.6-linux.tar.gz`: `sha256:cfd2e4c909791b16b4486d48a81097600808a4667b70c251b30db19f0c18d7e5`
  - `aster-cli-v0.5.6-kylin-x86_64.tar.gz`: `sha256:cfd2e4c909791b16b4486d48a81097600808a4667b70c251b30db19f0c18d7e5` (byte-identical to `linux`)
  - `aster-cli-v0.5.6-linux-arm64.tar.gz`: `sha256:2a4246e24f93f56c6c1ffd35f737581e2597a1f5b8f8106dcb797de3c6dad3df`
  - `aster-cli-v0.5.6-linux-musl.tar.gz`: `sha256:e802827a7d6ffed0faed7a778893a9856588b0d9b1d16ab9b33e2d616e8166e3`
  - `aster-cli-v0.5.6-linux-musl-arm64.tar.gz`: `sha256:0fdf87f0dc22f5333ef773049d2dee8ffa47e3e2da67edbd500fa20767154024`
  - `aster-cli-v0.5.6-windows.zip`: `sha256:c6a8286854007e539c08144eb2f20527070bb5a12f85e7342743caed0e8f425c`
- **Channel & Latest governance check**:
  - `aster-cli-stable/latest.json` and `v0.2.4/latest.json` both reference `aster-cli-v0.5.6` with matching SHA-256 digests.
  - Repository GitHub `Latest` remains Desktop `v0.2.4`.

## Verification Commands & Observed Results

### 1. Local Toolchain & CI Qualification (`macOS aarch64`, `rustc 1.97.1`, GitHub Actions)

- `cargo fmt --all -- --check && git diff --check` -> PASS (0 diffs).
- `python3.12 -m unittest -v tests/workspace_dependencies.py tests/release_governance.py tests/musl_linker_flags.py` -> PASS (31/31 tests).
- `cargo test --locked -p aster-core --lib -- porcelain:: tools::builtin::bash::tests::{command_span_begin_for_context_reuses_pre_execution_watch_once,bash_pre_spawn_cancel_returns_settled_without_spawning_sandbox_or_host,local_workspace_backend_owns_command_deadline_on_all_platforms,host_shell_spawn_refusal} tools::builtin::background:: tools::task::parallel_execution:: tools::task::tests::claim_loan:: fact_control::receipts::` -> PASS (240 passed, 0 failed).
- `cargo test --locked -p aster-pager --lib -- scrollback::` (on `23c3f51eb`: 1,084 passed, 0 failed) + `scrollback::blocks::tool::execute::` (on `785104a67`: PASS).
- `cargo clippy --locked -p aster-core --lib --no-deps` and `cargo clippy --locked -p aster-pager --lib --no-deps` -> PASS (0 errors).
- `cargo check --locked -p aster-core -p aster-acp -p aster-pager --lib` -> PASS (0 errors, 0 new warnings).
- GitHub CI on `785104a673736ecc86e1fddbe8dbe6d6c6b37c0a`:
  - `Qualify aster` (`48594720533`): **SUCCESS** (`ubuntu-latest`, `macos-latest`, `windows-latest` all green).
  - `Qualify aster-cli` (`48594720718`): **SUCCESS**.
  - `Rust` (`48594720406`): `desktop-frontend (aster)` PASS, `Static ACP (x86_64 musl)` PASS, `check (ubuntu-latest)` PASS (`check (macos-latest)` cancelled by GitHub runner queue before running).
  - `Cross-platform text` (`48594720589`): `ubuntu-latest` PASS, `windows-latest` PASS (`macos-latest` cancelled by GitHub runner queue with 0 executed steps).

### 2. Published-Binary E2E Verification (`aster-acp-v9.4.5` & `aster-cli-v0.5.6`)

Downloaded published archives from GitHub Releases into `/tmp/e2e-published-verify` (deleted after verification), verified SHA-256 against `SHA256SUMS` / `latest.json`, verified `BUILD_ID` match and `--version` (`aster 0.5.6 (785104a67373)` / `9.4.5`), then ran:

- **macOS ARM64 (`aster-cli-v0.5.6-macos.tar.gz`)**:
  - `cancel_lock` (263,000-file non-Git workspace, real `session/cancel` mid-`bash`): **PASSED** — `cancelSettleSec: 0.013` (13ms), `turn1StopReason: "cancelled"`, `turn2StopReason: "end_turn"`, `abortedUnsettledEvents: 0`, `unresolvedLockEvents: 0`, `exitCode: 0`.
  - `#372` (263,000-file non-Git workspace, catastrophic refusal -> recovery): **PASSED** — `budgetExceededObservedInFacts: true`, `mainModelTurns: 3`, `stopReason: "end_turn"`, `exitCode: 0`.
  - `#370` (refused `bash` confirmation in parallel batch -> `_aster/session/fork/prefix/v1`): **PASSED** — `permissionRequests: 1`, zero fabricated `"denied"` entries, `forkedStopReason: "end_turn"`, `exitCode: 0`.
  - `#360` (background task left alive until Run close): **PASSED** — `spawnedCount: 1`, `completedCount: 1`, `subagent_finished` delivered (`duration_ms: 65`), `stopReason: "end_turn"`, `exitCode: 0`.
  - `#363` (two `/compact` rounds with retained ok + error tool results): **PASSED** — `modelRequests: 6`, `stopReasons: ["end_turn", "end_turn", "end_turn"]`, `exitCode: 0`.
  - `tui_pty_render` (real 120×40 PTY launching published `aster 0.5.6` + `aster-acp 9.4.5`): **PASSED** — `renderedMarker: true`, `duplicateLineNumber85: false`, `smashedThoughtHeading: false`, `markdownCodeBlockObserved: true`, `exitCode: 0`.
- **Linux static musl (`OrbStack Ubuntu 24.04 ARM64` + `readelf` static checks)**:
  - `tests/acp_musl.py --machine x86_64 --no-launch` on published `aster-acp-v9.4.5-linux-musl.tar.gz`: **PASSED** (static ELF, zero `PT_INTERP`, zero `GLIBC_*`, RELRO, NX stack, zero `__ubsan_handle_*`).
  - `tests/cli_musl.py --machine x86_64 --no-launch` on published `aster-cli-v0.5.6-linux-musl.tar.gz`: **PASSED**.
  - `tests/acp_musl.py --machine aarch64` (with live launch) on published `aster-acp-v9.4.5-linux-musl-arm64.tar.gz`: **PASSED**.
  - `tests/cli_musl.py --machine aarch64` (with live launch) on published `aster-cli-v0.5.6-linux-musl-arm64.tar.gz`: **PASSED**.
  - Live `aster-acp-v9.4.5-linux-musl-arm64`: `#369` (`program_repo_map` + `program_code_search` via QuickJS `program` tool -> `stopReason: "end_turn"`, `toolResultCount: 2`, `exitCode: 0`, zero `SIGABRT`) & `#363` -> **PASSED**.
  - Live `aster-cli-v0.5.6-linux-musl-arm64`: `#369`, `#370`, `#360` (`subagent_finished`, `duration_ms: 55`) -> **PASSED**.

### 3. Local Studio Native Headed macOS Verification (`studio@734ad6260` + `aster@90cdaa0b5`)

- Built local Developer-ID `Aster.app` from `734ad6260` + `90cdaa0b5` (`just build-studio` + `pnpm package:host`; `desktop archive verified`, `signed=developer-id notarized=no releasable=no`) and ran live headed startup E2E (`e2e_studio_native.py`):
  - **PASSED**: `preLaunchDotAsterExists: false`, `postLaunchDotAsterCreated: true`, `postLaunchPersonalMaterialsDirCreated: true`, `personalLibraryUnavailableLogCount: 0`, `personalLibraryRefreshErrorCount: 0`, `bundledCatalogNotReadyWarnCount: 0`, `pageLoadedMs: 1586.6`, zero permission or install dialogs.
- `just studio-land-check` -> PASS.

## Issue & PR Disposition

- **Closed (published in `aster-acp-v9.4.5` + `aster-cli-v0.5.6` and E2E-verified on published binaries)**: `aster#369`, `aster#370`, `aster#372`, `aster#360`, `aster#363`.
- **Closed as superseded**: PR `aster#371` (landed via `90cdaa0b5`/`785104a67`), PR `studio#13` (landed via `734ad6260`).
- **Kept open (honest release/external blockers documented)**:
  - `studio#11`, `studio#12`: code landed & macOS native E2E passed; awaiting Windows x64 signed NSIS build/acceptance (`scripts/verify-studio-windows.ps1`) and published Desktop `v0.2.5`.
  - `aster#311`, `#324`, `#325`, `#326`, `#327`, `#335`, `#338`, `#347`, `#354`, `#355`, `#356`, `#357`, `#358`: Desktop `v0.2.5`-gated; local macOS `Aster.app` built & smoke-verified, but release is blocked on Apple notarization credentials (macOS) and a Windows x64 host (`#311`).
  - `aster#340`: live 2026-12-10 upstream probe hit HTTP 403 (`kimi-01`/`kimi-02`) and HTTP 429 code `1113` (`glm-01`/`glm-02`) — external provider quota/billing blocker.
  - `aster#336`: awaiting reporter visual re-verification on published `Aster 0.2.3+` against reporter's original session `01a21b05-...`.

## Follow-up 2026-12-11: Core/ACP 9.4.6 & Aster CLI 0.5.7 (Background & Subagent Session-Lock Root Causes)

### Scope & Source Commit

- **Parent repository (`aster-ai-lab/aster`, branch `main`)**:
  - `4d18d823a412130fd35140724e42f33304c98a36` — First-principles elimination of remaining background/subagent/child-watch false session-lock root causes (diagnosed from real session `06aad2c0 seq=534->538`) + Core/ACP `9.4.6` & Aster CLI `0.5.7`:
    - `crates/code/core/src/tools/builtin/background.rs`: Derived `background.output` (`event: exited`) `changed_paths` strictly from `effects.changes` (`effect_paths`, matching `subagent.settled`) so `budget_exceeded` background builds (>4,096 files) emit `changed_paths: []` aligned with `effects.changes: []` instead of failing `paths_match` into `debt.invalidate_evidence`; added `BackgroundTask::finish_unstarted` to settle pre-spawn admission refusals without emitting malformed/unbound facts; raised `BG_GRACE` (`2s -> 4s`, `< DEFAULT_SCOPE_CLOSE_TIMEOUT 6s`) and `observe_budget` (`1_200ms -> 3_200ms`).
    - `crates/code/core/src/fact_control/receipts.rs`: Allowed `subagent.settled` with `(effects.completeness == Complete || effects.budget_exceeded) && effects.unresolved_external_operations.is_empty()` to clear workspace-child debt while keeping genuine `budget_exceeded == false` gaps fail-closed.
    - `crates/code/core/src/porcelain.rs`, `tools/task.rs`, `tools/skill.rs`, `tools/builtin/bash.rs`: Replaced the remaining 4 uncancellable production `Watch::start` / `begin_workspace_child` sites with cancellable variants (`begin_workspace_child_cancellable` / `Watch::start_cancellable`) and pre-spawn cancel fast-settlement (`command_started: false`, `ToolErrorKind::Cancelled`).

### Published Releases & Digests

- **`aster-acp-v9.4.6`** (`4d18d823a412130fd35140724e42f33304c98a36`, Workflow Run `48700255202`, `--latest=false`):
  - `aster-acp-v9.4.6-macos.tar.gz`: `sha256:2fe1b7597d07ea6f026b7eabebb7ceece8f2e244801de70e33623842999fad23`
  - `aster-acp-v9.4.6-linux.tar.gz`: `sha256:d9c31778ebb5662ef1861a78134e726904e3f4ea217fbf54b9b36076a8bf7bba`
  - `aster-acp-v9.4.6-linux-musl.tar.gz`: `sha256:a8cb7ef737f251c6286f1f72d3c6f0179d2aeb204bdbf0af6cecb6f0c29d1e52`
  - `aster-acp-v9.4.6-linux-musl-arm64.tar.gz`: `sha256:0c5ef450066e1dabd06b142bdf43ec0892d272f4a975f59270dc53620195e75b`
  - `aster-acp-v9.4.6-windows.zip`: `sha256:0180bb63b1fcd085dbc45035d9ff401d57d45056fb64bda6155fac51ca6b81de`
- **`aster-cli-v0.5.7`** (`4d18d823a412130fd35140724e42f33304c98a36`, Workflow Run `48700255365`, Channel Run `48707289675`, `--latest=false`):
  - Shared `BUILD_ID` (`aarch64-apple-darwin`): `aster-cli-pair-v1:313adaba084df14acc7f1af908599afdf4e6ef80:aarch64-apple-darwin`
  - `aster-cli-v0.5.7-macos.tar.gz`: `sha256:5118e201d9d04cf6b921b5266c7aff567de7157da8fbcd5afccebadbd6983730`
  - `aster-cli-v0.5.7-linux.tar.gz`: `sha256:62e855c98a30714850e209816cce7c44bee31ec05baf2213edaf005210deb896`
  - `aster-cli-v0.5.7-kylin-x86_64.tar.gz`: `sha256:62e855c98a30714850e209816cce7c44bee31ec05baf2213edaf005210deb896` (byte-identical to `linux`)
  - `aster-cli-v0.5.7-linux-arm64.tar.gz`: `sha256:5070a9bbca04a5bf408f7b78082f905b6d6da805dfab2f9caaf5d1bf864d9571`
  - `aster-cli-v0.5.7-linux-musl.tar.gz`: `sha256:47b86395408fac56fdff643d35a753b176385bb7bdbb4c933a3f0766ade06c1b`
  - `aster-cli-v0.5.7-linux-musl-arm64.tar.gz`: `sha256:81d4b1922c0f65009263d4d29099b001fd168d600af7d2f2e95a856982964e9e`
  - `aster-cli-v0.5.7-windows.zip`: `sha256:18b1098c1b12ccae8dc546a6b3bc07e3f70b89d0dacb7c920757e58b26a52fe6`
- **Channel & Latest governance check**:
  - `aster-cli-stable/latest.json` and `v0.2.4/latest.json` both reference `aster-cli-v0.5.7` with matching SHA-256 digests.
  - Repository GitHub `Latest` remains Desktop `v0.2.4`.

### Verification Commands & Observed Results (`4d18d823a`, `aster-acp-v9.4.6`, `aster-cli-v0.5.7`)

- **Local & CI Qualification**:
  - `cargo test --locked -p aster-core` focused background/receipts/porcelain/task/skill/bash suite (67 passed, 0 failed, including `background_budget_exceeded_with_aligned_empty_changed_paths_settles_without_locking`, `subagent_settled_with_budget_exceeded_clears_workspace_child_debt`, and `background_budget_exceeded_build_writes_aligned_changed_paths_and_settles`) + `aster-acp::turn_cancel` -> PASS.
  - `cargo clippy --locked -p aster-core --all-targets --no-deps`, `cargo clippy --locked -p aster-acp --all-targets --no-deps`, `cargo fmt --all -- --check`, `git diff --check`, and `python3.12 -m unittest` (`workspace_dependencies.py`, `release_governance.py`, `musl_linker_flags.py`: 31/31) -> PASS.
  - GitHub CI on `4d18d823a412130fd35140724e42f33304c98a36`: `Qualify aster` (`48686657072`, `ubuntu-latest` / `macos-latest` / `windows-latest`), `Qualify aster-cli` (`48686656998`), `Cross-platform text` (`48686657007`) -> all **SUCCESS**.
- **Published-Binary E2E Verification (`aster-acp-v9.4.6` & `aster-cli-v0.5.7`)**:
  - Downloaded published archives into `/tmp/e2e-published-verify-057` (deleted after verification), verified SHA-256 against `SHA256SUMS` / `latest.json`, `BUILD_ID`, and `--version` (`aster 0.5.7 (4d18d823a412)` / `9.4.6`):
  - **macOS ARM64 (`aster-cli-v0.5.7-macos.tar.gz`)**:
    - `bg_budget_lock` (reproducing `06aad2c0`, 4,200 files > `MAX_TOOL_EFFECT_PATHS`): **PASSED** — `createdFiles: 4200`, `bgBudgetExceededFactSeen: true`, `bgChangedPathsLen: 0`, `turn1StopReason: "end_turn"`, `turn2StopReason: "end_turn"`, `unresolvedLockEvents: 0`, `exitCode: 0`.
    - `cancel_lock` (263,000-file non-Git workspace, mid-`bash` `session/cancel`): **PASSED** — `cancelSettleSec: 0.017`, `turn1StopReason: "cancelled"`, `turn2StopReason: "end_turn"`, `abortedUnsettledEvents: 0`, `unresolvedLockEvents: 0`, `exitCode: 0`.
    - `#372`, `#370`, `#360` (`subagent_finished`, `duration_ms: 63`), `#363` (`modelRequests: 6`), `tui_pty_render` (`duplicateLineNumber85: false`, `smashedThoughtHeading: false`, `markdownCodeBlockObserved: true`): all **PASSED**.
  - **macOS ARM64 standalone (`aster-acp-v9.4.6-macos.tar.gz`)**:
    - `bg_budget_lock`: **PASSED** (`createdFiles: 4200`, `bgBudgetExceededFactSeen: true`, `bgChangedPathsLen: 0`, `unresolvedLockEvents: 0`, `exitCode: 0`).
  - **Linux static musl (`OrbStack Ubuntu 24.04 ARM64`)**:
    - `tests/acp_musl.py` & `tests/cli_musl.py` (`x86_64 --no-launch` and `aarch64` with live launch) on published `aster-acp-v9.4.6` & `aster-cli-v0.5.7`: **PASSED** (static ELF, zero `PT_INTERP`, zero `GLIBC_*`, RELRO, NX stack, zero `__ubsan_handle_*`).
    - Live `aster-cli-v0.5.7-linux-musl-arm64` & `aster-acp-v9.4.6-linux-musl-arm64`: `bg_budget_lock` (`bgBudgetExceededFactSeen: true`, `bgChangedPathsLen: 0`, `unresolvedLockEvents: 0`) and `#369` (`stopReason: "end_turn"`, `toolResultCount: 2`, zero `SIGABRT`) -> all **PASSED**.

## Explicitly not claimed

- **macOS Desktop `v0.2.5` notarization & publication**: Not executed; neither local Keychain nor GitHub Actions secrets contain Apple notarization credentials (`ASTER_NOTARY_PROFILE` / App Store Connect API key).
- **Native Windows x64 Studio NSIS packaging & shortcut acceptance (`#311`, `studio#11`, `studio#12`)**: Not executed; no Windows x64 host is available in this environment (`Qualify aster` `windows-latest` verified Rust Core/ACP portable tests only, not the NSIS desktop installer).
- **Live execution of `x86_64` musl / glibc or Windows published CLI/ACP binaries**: Static ELF/RELRO/NX/no-UBSan verification ran on both `x86_64` and `aarch64` musl archives, and CI ran `x86_64` Linux & Windows builds/tests, while local live published-binary execution ran on `aarch64-apple-darwin` and `aarch64-unknown-linux-musl` (OrbStack Ubuntu 24.04 ARM64).
- **`#340` live Kimi/GLM segmented latency re-measurement**: Blocked by upstream HTTP 403 / 429 (`1113`) responses during 2026-12-10 probes.
- **`#336` reporter session visual re-check**: Original session `01a21b05-...` is not present on this machine.
