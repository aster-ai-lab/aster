# Desktop issues 376–378 · 2026-12-16

## Scope

Ran `gh api --paginate 'repos/aster-ai-lab/aster/issues?state=all&per_page=100'`
excluding pull requests. Of 345 issues, 338 were closed. The open Desktop reports
were #376 (credential setup), #377 (Codex compatibility) and #378 (persistent
configuration). Rechecking open issues also returned #373–375 (raw ACP and
background jobs) and #379 (terminal rendering). Those have separate reproduction
paths. Closed Desktop reports included #336–340 (math rendering, draft retention,
first send, permissions, latency) and #353 (categories). Older Studio updates
and host startup reports include #245 and #311. No issue state was changed.

## Verification

macOS arm64, Rust 1.99.1 in apps/desktop. Commands below run there except TLC.
Before the fix the missing-variable test accepted a replacement overlay and
the legacy protocol fixture got NotResumable for method-not-found.

- `cargo test --locked -p aster-proto` regenerated bindings.
- `cargo fmt --all -- --check`, `cargo test --locked --workspace --all-features`
  and `cargo clippy --locked --workspace --all-targets --all-features -- -D warnings`.
  451 Rust harness tests passed, 13 ignored. Custom main fixtures report separately.
- `cargo test --locked -p aster-agent-codex --test fake_app_server` passed.
  The child app server exercised successful history fallback, both history
  methods unavailable, two failed resumes, persistent vs temporary metadata
  and rejected effort followed by a successful setting change retaining the old effort.
- `pnpm --dir apps/web` with check:i18n, typecheck, test and build passed.
  1,154 keys in 8 locales and 90 tests in 14 files.
- `cargo build --locked -p aster-cli --all-features --bin aster-client`,
  then fresh renderer with isolated HOME, synthetic environment, bundled
  aster-acp and `aster-client serve --port 0`.
- `ASTER_SMOKE_TLS_PROXY=1 TMPDIR=/tmp CHROME_PATH="$CHROME_PATH" node apps/web/scripts/smoke.mjs`
  passed the production browser and HTTPS proxy scenarios including draft
  switching, streaming, approvals, interruption, reconnect, revocation and
  13 preview fixtures covering Office, HTML, Markdown, SVG, PNG, PDF, JSON,
  text, oversized and binary inputs.
- Temporary Playwright drivers ran via `node /tmp/aster-issues/provider.cjs "$PWD/../../target/release/aster-acp"`
  and `node /tmp/aster-issues/legacy.cjs "$PWD/../../target/release/aster-acp"`.
  Missing credentials kept the dialog open and wrote no provider. Retrying
  with a synthetic variable stored its reference only. The registered path and
  model survived host restart and the main ACL was byte-identical.
  A controlled Codex subprocess returned one model and -32601. Checked the
  warning, version, failed send, editable composer, reload and restored history
  after restarting with a compatible history response.
- `swiftc /tmp/AXAster.swift -o /tmp/aster-issues/ax/AXAster` and
  `python3 /tmp/aster-issues/ax/run.py "$PWD/../../target/release/aster-acp"`
  loaded the fresh settings route in a nonactivating WebKit panel.
  agent-desktop snapshots, accessibility click and two window screenshots
  verified the connection form and variable help with focus false at each check.

## Formal verification

From specs/tla, for each model M, ran
`java -Xmx768m -XX:+UseParallelGC -cp "$HOME/.cache/model-check-design/tla2tools-1.7.4.jar" tlc2.TLC -workers 2 -metadir "$(mktemp -d)" -config "$M.cfg" "$M.tla"`.
All seven searches finished with empty queues and no errors.

| Model | Distinct states |
| --- | ---: |
| DesktopProviderRecovery | 288 |
| DesktopAcp | 256 |
| AcpLoadPublication | 63 |
| AcpToolReplay | 1,245 |
| AcpStdioToolSettlement | 116 |
| DesktopSchedule | 26,282 |
| DesktopWorkspace | 17,877 |

DesktopProviderRecovery models successful and rejected configuration changes,
failure before registration, effort retention, recovery evidence and retry
availability. Its variables abstract file and registration changes as one step.

## Explicitly not claimed

No exhaustive proof of Rust, crash atomicity, remote credential validity,
live paid Codex requests, exact historical Codex installations, signed Tauri
bundle automation, Windows/Linux runtime runs or revalidation of every closed
report. The temporary browser and accessibility drivers are local run artifacts.

## Visible agent-desktop follow-up and Aster subscriptions

Rebuilt with `cargo build --locked -p aster-cli --all-features --bin aster-client`
and `pnpm --dir apps/web build` under apps/desktop. The final web build
also passed check:i18n (1,158 keys, eight locales), typecheck and 92 tests
in 15 files, including two argument-preservation regressions.

Compiled the visible nonactivating panel with
`swiftc Live.swift -o AXAster` in /tmp/aster-issues/live. Ran
`python3 -u /tmp/aster-issues/live/drive.py` from apps/desktop. This used
an isolated host with the production web build, agent-desktop snapshot,
click (AXPress), set-value (AXValue) and screenshot. No physical input
or focus commands. Each accepted capture checked is_focused=false.
The initial floating layer was undiscoverable. Used the normal window layer,
retried timed-out screenshots and reloaded the host after rebuilding the UI.
The first field assignment targeted the previously selected field. Repeated
with explicit semantic clicks and verified values before submitting.

| Cases | Observed outcome |
| --- | --- |
| 01–04 | Missing variable rejected, correction saved, registered path and model preserved on restart |
| 05–07 | Legacy Codex subprocess, single-model guidance, failed resume, retained draft, restored compatible history |
| 08–13 | Default off, enable Codex, restart, add Grok, remove independently, preserve previous arguments |
| 14–15 | Cursor enabled, restarted, disabled with isolated HOME and keychain lookup disabled |
| 16–19 | Mixed-case filter, enable filtered row, collapse count, reopen with selection, empty results, clear, provider search |

Ran `python3 verify.py` against 18 switch snapshots and
`python3 replay.py && node check.cjs` to decode all 30 selected window
captures in the local replay. No real subscription account, entitlement,
billing or inference was tested. The panel hosts WebKit and the Desktop
service, not an installed production Tauri bundle.

### Supervised visible rerun of subscription settings

Rebuilt from apps/desktop with `cargo build --locked -p aster-cli --all-features --bin aster-client`
and `pnpm --dir apps/web build`. Compiled the nonactivating WebKit panel with
`swiftc Live.swift -o AXAster` in /tmp/aster-live-ozR3aA and launched
`python3 -u /tmp/aster-live-ozR3aA/drive.py` from apps/desktop.
The temporary suite ran first() and second() against isolated settings.
13/13 visible checks passed, including restarting the service with two
sources selected. All 15 input actions used semantic delivery. Window focus
was false at each checked capture. The final import arguments were empty.
`python3 replay.py && node check.cjs` decoded all 13 selected screenshots.
The test covers UI and launch settings, excluding authenticated inference
and activation behavior of a packaged application.

### Windows verification on 4090

Windows x64 build 22631. Rust 1.98.1 and Node 26.8.1. Exported the current
apps/desktop working files (including new bindings and subscription tests)
to D:\tmp\aster376. Reused Cargo's Windows build cache. The adjacent ACP
companion was the existing 0.7.3 Windows build. Used isolated HOME,
ASTER_HOME, profile and WebView2 directories. No installed copy was updated.

- `pnpm.cmd --dir apps/web install --frozen-lockfile --offline`, build,
  check:i18n and test passed with 1,158 keys, 8 languages, 92 tests in 15 files.
- `cargo build --locked -p aster-cli --all-features --bin aster-client -p aster-desktop --bin Aster`
  passed. `cargo test --locked -p aster-agent-codex --test fake_app_server`
  passed, and `cargo test --locked -p aster-core --all-features providers:: --lib`
  passed all four selected tests.
- Ran `node apps/web/scripts/smoke.mjs` with ASTER_SMOKE_TLS_PROXY=1 under
  the interactive console. The 13 file previews, production chat workflow,
  HTTPS proxy, reconnection and revocation suites passed.
- Ran `node provider.cjs`, `node legacy.cjs` and `node accounts.cjs` with
  headless Chrome and the fresh Windows service. All exited 0. Verified
  provider validation, persistence, unchanged main ACL, single-model
  warning, rejected resume and compatible history recovery using a simulated
  Codex child. All 13 account cases passed including restarting the service.
  The first run checked too early after 1.1 seconds. The rerun waited for the
  controls to be enabled with the expected state, then checked the saved args.
- Ran `python -u ui.py` to launch `native\Aster.exe --new-instance` and
  agent-desktop scoped to that window. Generic click on a switch or disclosure
  did not reliably perform the action. Used check/uncheck and expand/collapse.
  UIA sometimes reported an immediate postcondition failure. Confirmed the
  eventual states separately with screenshots, accessible labels and the
  saved configuration. Verified filters, empty state, fold/reopen, independent
  toggles, reset and legacy history warning. Verified all Desktop-managed
  imports were cleared. The app exited 0 and four test tasks were removed.
  The local replay /tmp/aster-win376/replay.html includes 19 checked captures.

#### Explicitly not claimed for Windows

Focus isolation failed on initial native launch despite SW_SHOWNOACTIVATE.
The initial background assertion failed. Later checks tracked functional
results separately and 18 snapshots reported the test window unfocused.
No physical mouse automation. The restart test restarted the service in
the browser suite. No second native launch, live paid subscriptions, real
Codex sign-in, installer upgrade or full Windows Rust workspace run.
