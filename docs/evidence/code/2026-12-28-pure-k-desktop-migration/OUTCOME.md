# Pure-K Core, ACP & Desktop/ToWork Migration, Live `kimi-03/k3.2-flash` & Bombadil E2E Evidence

Date: 2026-12-28 / 2026-12-29
Host: macOS 27.2.1 (`darwin-arm64`), K compiler `v0.9.3` (stable) and `v1.0.1-rc.1` (RC), OpenJDK 17 (`tla2tools-1.7.4.jar`), Z3, Playwright Chromium (`chromium-1260` / `chromium_headless_shell-1260`), Bombadil `v0.9.0`.
Real model: `kimi-03/k3.2-flash` from `~/.aster/config.acl` via metered HTTPS loopback relay (`scripts/kact/kimi.py`, unaltered request body, TLS verified, zero credentials retained).

## Summary of Changes

1. **Multi-Threaded Streaming Pure-K Desktop & ToWork Host (`k/apps/aster-desktop/`)**:
   - `policy.k` + frozen contract `k/verification/desktop_policy.lock`: 7 formally verified pure policy functions (`rpc_allowed`, `seq_next`, `event_deliverable`, `office_replace_allowed`, `path_within_workspace`, `turn_next`, `slot_admitted`).
   - `http.k`: Loopback `Host`/`Origin` enforcement, `/api/health`, `/api/auth/local`, `/api/auth/session`, `GET/PUT /api/workspace/file` (SHA-256 `If-Match` / `412` / `428`, OOXML container + part-preservation check via `aster_office.container`), `GET/PUT/DELETE /api/workspace/office-draft`, static SPA serving.
   - `acp_runtime.k`: Persistent warm K `aster-acp` worker (5ms poll latency) supporting `initialize`, `session/new` & `session/load` (`asterHost` + `officeTools`), real-time streaming of thought/text/tool calls/commands/permissions, `session/cancel`, `session/set_model`, `session/set_mode`, interrupted-turn resume (`aster/resumeInterruptedTurn`), and per-product `ASTER_HOME` isolation.
   - `websocket.k`, `data.k`, `events.k`, `main.k`: Single-owner `Hub` event loop, strict monotonic `seq`, consistent `turnId`, live+persisted `threads.list` merging across `state` and `<cwd>/.aster`, `workspace.entry` (`create`/`move`/`trash` bounded by `desktop_policy::path_within_workspace`), dynamic model/option catalog, rich `desktop-items.json` snapshot persistence, and interrupted-turn detection/resume via `aster_core.effect_log` + `aster_core.prefix`.
   - `k/verification/DesktopHost.tla` + `k/verification/DesktopHost.cfg`: Bounded TLA+ model of auth gating, monotonic sequencing, turn lifecycle settlement, and conditional Office replacement.
2. **Aster Desktop (`apps/desktop`, bumped to `0.8.4`) & ToWork (`apps/work`, bumped to `0.8.4`) Pure-K Cutover & Multi-Target Packaging**:
   - `src-tauri/src/core.rs` & `src-tauri/src/files.rs` (both products): Launch URL `/#token={token}`, per-product state dir (`ASTER_DESKTOP_STATE` / `TOWORK_DESKTOP_STATE`), ToWork bundled `towork.acl`, bundled `Resources/web` resolution, removed dead Rust `Server::bind` fallback, direct `<state>/desktop-recovery.json` recovery in pure-K mode.
   - `scripts/build-desktop-host.py`: Added cross-target K compilation (`darwin-arm64`, `darwin-x64`, `win32-x64`, `win32-arm64`, `linux-x64`, `linux-arm64`) and verified `darwin-x64` (`x86_64`) build.
   - `scripts/build-desktop-macos.sh`, `apps/work/scripts/build-macos.sh`, `scripts/build-desktop-intel.sh`, `scripts/build-desktop-windows-cross.sh`, `scripts/build-desktop-linux.sh`, `scripts/build-desktop-linux-debs.sh`, `apps/{desktop,work}/scripts/dev-macos.sh`, `scripts/kact/local.py`: Bundle `aster-desktop-host` and static `web` assets alongside `aster-acp` across all targets.
   - `.kact/products.json`, `scripts/kact/{bombadil,desktop_checks,desktop_recovery,desktop_host,live_desktop,bombadil_desktop_full}.py`, `tests/bombadil/desktop_full.ts`: Wired E2E harnesses to pure-K `aster-desktop-host` + pure-K `aster-acp` and added full-feature Bombadil browser specification.

## Verified Commands & Actual Results

### 1. Real-Model `kimi-03/k3.2-flash` End-to-End Suites
Source-verified pair: `aster-cli-pair-v1:d8f44099296fa86641eaf7f0a8d17ced5376f003:aarch64-apple-darwin` (`target/k-local/darwin-arm64/d8f44099296fa86641eaf7f0a8d17ced5376f003/bin`).
- **Core & ACP 32-Feature Live Matrix** (`scripts/kact/live_features.py --live --meter --arm B <pair>/aster-acp`):
  - Result: **32/32 PASS (`failures: []`)** — `read` (4.15s), `write` (4.42s), `edit` (5.93s), `patch` (4.27s), `glob_recursive` (4.21s), `grep_file` (4.14s), `shell` (3.83s), `bash_intent` (4.90s), `artifact_read` (8.62s), `git_status` (5.11s), `git_diff` (5.12s), `worktree` (6.04s), `office_docx` (4.83s), `office_xlsx` (6.77s), `office_pptx` (5.54s), `office_read` (4.18s), `structured` (5.25s), `compact` (12.24s), `fork` (9.88s), `reload` (7.68s), `cancel` (2.50s), `recovery` (9.13s), `task_background` (7.13s), `mcp_stdio` (4.30s), `skill` (3.69s), `plan` (9.14s), `program_compute` (4.79s), `memory` (6.16s), `wiki` (4.49s), `automatic_title` (4.24s), `model_option` (2.19s), `posture` (4.67s).
- **Aster Desktop & ToWork Playwright Live Challenges** (`scripts/kact/live_desktop.py --live` on pure-K `aster-desktop-host` + pure-K `aster-acp`):
  - Aster Desktop: `python-01` (2.82s), `read_file-01` (3.41s), `chinese-01` (2.38s), `bugfix-01` (1.89s), `read_reason-01` (3.87s), `shell-01` (2.66s) — **6/6 PASS** (0 RPC/frame/page errors, reload verified, child `aster-acp` verified).
  - ToWork: `python-01` (2.32s), `read_file-01` (3.25s) — **2/2 PASS**.
- **Aster Desktop Live Office + Word Editor + Settings** (`kimi-03/k3.2-flash`):
  - Created `report.docx` (1,520 bytes) via K `aster-acp` `office_file`, auto-opened in ProseMirror Word editor with exact verified token, opened `/settings` cleanly — **PASS** (3.65s, 0 page errors).

### 2. Bombadil (`antithesishq/bombadil v0.9.0`) End-to-End Suites
- **Standard 3-Run Matrix + Audit** (`scripts/kact/bombadil.py --app all --runs 3 --seconds 30` + `--audit`):
  - `tui` × 3: 4,043 / 3,917 / 3,721 states (`['first', 'menu', 'sent', 'second', 'resize']`) — **3/3 PASS**.
  - `desktop` × 3: 1,714 / 1,745 / 1,753 states (`['ready', 'menu', 'sent', 'first', 'followup', 'second', 'reload', 'restored', 'resize']`) — **3/3 PASS**.
  - `work` × 3: 1,742 / 1,763 / 1,763 states — **3/3 PASS**.
  - `Bombadil audit passed 9 traces, 22161 states`.
- **Full-Feature Aster Desktop & ToWork Bombadil Suite** (`tests/bombadil/desktop_full.ts` + `scripts/kact/bombadil_desktop_full.py`, testing slash menu, multi-turn tool read + recall, right workspace drawer, file preview, full page reload restoration, viewport resizes, zero horizontal overflow, zero uncaught/JSON-RPC errors):
  - Fixture runs (`desktop` × 2, `work` × 2): 2,060 / 2,059 / 2,056 / 2,052 states — **4/4 PASS** (all 9 milestones including `workspace` and `file_preview`).
  - Live `kimi-03/k3.2-flash` runs:
    - `desktop`: **2,622 states, 1,136 actions**, all 9 milestones, 5 metered requests, 0 HTTP failures — **PASS**.
    - `work`: **2,652 states, 1,174 actions**, all 9 milestones, 5 metered requests, 0 HTTP failures — **PASS**.

### 3. Deterministic Recovery, Office & Unit Checks
- **Playwright Interrupted-Turn Recovery E2E** (`scripts/kact/desktop_recovery.py`): `desktop` live, `work` live, `desktop` restart, `work` restart — **4/4 PASS**.
- **Playwright Office Delivery, Conflict & Batch Review E2E** (`desktop_office_checks.office`): `desktop/cards`, `desktop/links`, `work/cards`, `work/links` — **4/4 PASS**.
- **Unit & Contract Checks**:
  - `scripts/kact/unit.py`: **373/373** compiled native K unit tests passed.
  - `scripts/kact/candidate.py smoke` & `scripts/kact/desktop_host.py smoke`: **PASS**.
  - `scripts/build-desktop-host.py darwin-x64`: **PASS** (`x86_64`).
  - `scripts/kact` Python unittests: **624** tests passed (`0` failed).
  - `apps/desktop` & `apps/work` (`0.8.4`): `vitest` (44 test files each), `typecheck`, `check:i18n`, `cargo test` (22 passed each), `cargo clippy` (0 warnings), `cargo fmt --check`, `scripts/desktop_shared.py` (91 shared sources), `tests/workspace_dependencies.py` (9/9), `tests/release_governance.py` (20/20), `candidate.py doctor` — all **PASS**.

### 4. Final Formal Verification (on Frozen Release `k/` Sources)
- `formal.py` stable (`v0.9.3`) & `--rc` (`v1.0.1-rc.1`) + `formal_audit.py`: **302** SMT obligations verified and replayed by Z3 + **257,336** distinct TLA+ states across **14** bounded models per lane, cross-lane digest `48f4ccb7c002bbf3dd616dd71f0676cc25415cd1e7be0983ba1a1d4f79b6fd67` — **PASS**.
- `formal_state.py`: 256 journals, 1,536 cuts, 6,656 rows, 66,568 production decisions, **51,432** distinct states across 5 bounded models, all planted mutants caught — **PASS**.
- `k/apps/aster-desktop/policy.k`: **27/27** SMT obligations proved (builtin + Z3 cross-check + frozen `desktop_policy.lock` + `cert_verified=true` + 27/27 independent Z3 SMT2 replay) — **PASS**.
- `k/verification/DesktopHost.tla` (48,406 generated / 4,158 distinct states), `SourcePin.tla` (576 distinct), `StreamEnd.tla` (310 distinct), `WikiRetry.tla` (100 distinct) — **0 errors**.

### 5. Release Packaging, Apple Signing/Notarization & GitHub Release Status
- **Git Commits Pushed to `origin/main`**:
  - Root `aster-ai-lab/aster`: `58d51368881a8abd3cbdfe366472c07a05ea8411`
  - Submodule `aster-ai-lab/desktop` (`apps/desktop`): `54db24f3375e12e0bf2f290bc248bd81bc692577`
  - Submodule `kense-labs/towork` (`apps/work`): `282a7dcb63e093d935dec85e223b9db4d2f07ecc`
  - Uncommitted local packaging follow-up (held so `58d5136888` CI qualification is not auto-cancelled): `scripts/check_desktop_office.py` + `tests/desktop_kylin_native.py` (`6/6` passed) to verify the 20 packaged Office resources inside pure-K `Resources/web` (or `web/`) when `aster-desktop-host` is present alongside the thin Tauri binary.
- **macOS `0.8.4` Signed & Apple-Notarized Packages (`target/release-0.8.4/{Aster,ToWork}/`, Developer ID `5L9P7TS6DM`, 8/8 Apple Notarizations `Accepted`, `codesign --verify --deep --strict`, `xcrun stapler validate`, `spctl --assess` `Notarized Developer ID`, read-only DMG mount & `.app.tar.gz` extract verified)**:
  - `Aster-0.8.4-macos-arm64.dmg` — SHA-256 `0a69fad008c571692206519ff3b89ad86c96c4f65235b349c9cffedff4f628ff` (app notary `5fcd7dd7-cbcf-4a63-9405-c6de4280e2df`, dmg notary `1764c8c2-9004-40d9-99b0-5acea71dece2`)
  - `Aster-0.8.4-macos-arm64.app.tar.gz` — SHA-256 `52dac56b1e5e6b868b6e6c74bdb0fd537dea1b82236c9dcb6d4085450d7ab785`
  - `Aster-0.8.4-macos-x64.dmg` — SHA-256 `ff6331ef566a7f0142a66c217a3711040cdb68a739676501ba1c002215361555` (app notary `e41e23d2-251d-4eee-8c01-ee52feae0bae`, dmg notary `377449b6-58f1-4e4a-8963-7e1dd7ec8682`)
  - `Aster-0.8.4-macos-x64.app.tar.gz` — SHA-256 `d448efe38b8accd009c0343cbfedbd0e7d561be6e92b6d8ba223304cd1736e22`
  - `ToWork-0.8.4-macos-arm64.dmg` — SHA-256 `66761db276ad82cf49e71d92ff23b238d485b13542648464e03b03a138a0d815` (app notary `bc49cffc-9628-4d6e-bea9-3126291e35b4`, dmg notary `af482acb-5e94-441d-a037-1cf1f4baf1e0`)
  - `ToWork-0.8.4-macos-arm64.app.tar.gz` — SHA-256 `6e28e570aa473a07069c9526eec6767ee7b7ae907bebb2cce26e09c6073461cb`
  - `ToWork-0.8.4-macos-x64.dmg` — SHA-256 `ee2d349c5ce61aa6f66ac2d2bc330253630f57eded7efb096863a1331a7d0f5c` (app notary `5b0ea692-8728-44a3-8d3c-deb45330b4e8`, dmg notary `deda8671-6d76-40d0-90bc-50a6de7fb36c`)
  - `ToWork-0.8.4-macos-x64.app.tar.gz` — SHA-256 `07c703c7f1dede04d222237d736b19b968da4aa0e312a3a999ceab09a8a5769b`
- **GitHub Actions CI & Tag Releases**:
  - Tag `aster-cli-v0.6.4` pushed on `58d51368881a8abd3cbdfe366472c07a05ea8411` (`Release aster-cli` run `52344146747`, `Qualify aster-cli` run `52343520486`, `Qualify aster` run `52343520640` — currently queued behind 30+ earlier org GitHub Actions runs).
  - Tag `aster-acp-v9.5.2` intentionally NOT pushed yet because `.github/workflows/release-code.yml` requires `Qualify aster` (`52343520640`) on `58d5136888` to finish with `conclusion == "success"` first (5-minute non-polling gate).

## Explicitly Not Claimed

- **Native Windows and Linux runtime execution**: Native execution and E2E suites ran on macOS `darwin-arm64`; Windows/Linux runtime execution is not claimed from this local host (GitHub Actions `release-code.yml` / `release-aster-cli.yml` run Linux & Windows native probes for Core/ACP/CLI).
- **6-Platform Signed Desktop `v0.8.4` Promotion without Local Updater Keys / Cross-Compilers**: `scripts/publish_desktop.py` requires all 6 platform installers + 6 Tauri updater `.sig` files signed with the private updater keys matching `updater.pub` (`764B9EFAF0B9307A`) for `Aster` and `ToWork`. Those updater private keys and `cargo-xwin`/`cargo-zigbuild`/`lld-link` are not installed on this host, so unsigned or partial desktop releases are NOT forced onto GitHub Latest.
- **GitHub Release publication of `aster-acp-v9.5.2` and `aster-cli-v0.6.4`**: Not yet marked published because GitHub Actions org queue still holds `Qualify aster` (`52343520640`), `Qualify aster-cli` (`52343520486`), and `Release aster-cli` (`52344146747`).
