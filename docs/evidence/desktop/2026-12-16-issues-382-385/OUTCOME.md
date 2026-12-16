# Desktop issue review, 16 December 2026

## Scope

Reviewed the [issue tracker](https://github.com/aster-ai-lab/aster/issues) in descending creation order and cross-checked the inventory with the REST API. GitHub search paginated by creation date and the following command both returned 350 issues excluding pull requests. Eight were open and 342 were closed. The open set was 376, 377, 378 and 381 through 385. No GitHub metadata changed.

```sh
gh api --paginate 'repos/aster-ai-lab/aster/issues?state=all&per_page=100' --jq '.[] | select(.pull_request==null)|[.number,.state,.title]|@tsv'
```

Screened closed issue titles for regressions. Historical Studio reports include startup, model services, workspace and automation issues. Current Desktop reports include 336–340 and 353. Used the Desktop smoke, schedule, catalog and history suites for related paths. Closed issues, independent TUI, Office engine and harness reports were not counted as outstanding Desktop defects.

## Open issue disposition

| Issue | Finding and check |
| --- | --- |
| [385](https://github.com/aster-ai-lab/aster/issues/385) | The system opener returned success for a project directory and launched a folder browser. A stub opener reproduced the invalid success. Resolve supported editor commands first, then installed macOS bundles in user and system Applications directories. A directory with no suitable editor returns a translated error. File fallback and executable restrictions remain. A project menu click delivered one exact path containing spaces and Chinese characters to a recording code executable. Rust checks exercise a missing editor and bundle selection. |
| [384](https://github.com/aster-ai-lab/aster/issues/384) | Archived history still contributed to the project count. The list lost explicit membership. The isolated project count before the change was 1 after adding, 0 after archiving and leaving, 0 after selecting the same path again. After the change those counts were 1, 1, 1 and the count remained 1 across a host restart. Search, hidden and quick-chat filters still apply. |
| [383](https://github.com/aster-ai-lab/aster/issues/383) | Repeated turn start used to report a truncated reply even before a text delta. ACP now sends responseStarted based on this attempt. Unknown retries are neutral. Aster closes an interrupted message before the next stream. Codex willRetry warnings preserve the final error. A local HTTP 503, incomplete SSE with partial text and successful third request produced two distinct messages separated by the interruption notice. The first experiment exposed concatenation, which the fake ACP suite now guards. |
| [382](https://github.com/aster-ai-lab/aster/issues/382) | Work log truncation hid the RPC diagnostic. Error notices now wrap, allow text selection and copy the displayed text. Tested a loopback HTTP 400 and a multiline unbroken 256-character fixture. Clipboard equality covers the diagnostic received by Desktop after upstream redaction and limits. |
| [381](https://github.com/aster-ai-lab/aster/issues/381) | Existing picker change verified with invalid input, cancellation, create, collision and explicit selection. Also verified creation and selection through macOS accessibility. |
| [378](https://github.com/aster-ai-lab/aster/issues/378) | Existing overlay disclosure and expanded source path inspected. Editing a connection left the original ACL unchanged. |
| [377](https://github.com/aster-ai-lab/aster/issues/377) | Existing compatibility handling verified against a controlled Codex process reporting 0.144.4, a one-model catalog and unsupported resume. Composer remained editable and recovered history loaded. |
| [376](https://github.com/aster-ai-lab/aster/issues/376) | Existing environment and system-store form tested. A synthetic key was saved, absent from configuration and overlay text, blank on reopen, then cleared. Model limits persisted. An isolated HOME without the login keychain correctly rejected the save. The successful run used the login keychain and isolated Desktop state. |

## Build and verification

macOS 27.2 arm64. Parent Rust 1.97.1. Desktop Rust 1.99.1. Commands below ran at the parent root, then in the Desktop submodule. The working tree included earlier unreleased changes.

```sh
cargo fmt --all -- --check
cargo build --locked -p aster-acp --bin aster-acp
cargo check --locked --workspace --all-targets
cargo check --locked -p aster-core --features ci-all,deep-live
cargo clippy --locked -p aster-acp --all-targets --no-deps
RUST_MIN_STACK=16777216 cargo test --locked -p aster-acp --lib --test v912_seam -- --test-threads=3
cd apps/desktop
pnpm --dir apps/web check:i18n
pnpm --dir apps/web test
pnpm --dir apps/web typecheck
pnpm --dir apps/web build
cargo build --locked -p aster-cli --all-features --bin aster-client
cargo build --locked -p aster-desktop --bin Aster
cargo fmt --all -- --check
cargo test --locked --workspace --all-features
cargo clippy --locked --workspace --all-targets --all-features -- -D warnings
cargo clippy --locked -p aster-agent-acp --all-targets --all-features --no-deps
```

Parent checks passed. ACP library 598 passed and 10 ignored. Seam 13 passed and 1 ignored. Initial default-stack run overflowed, then the concurrent wiki publication check observed not-ready. Running with the stack and worker count above passed without changing assertions. Parent Clippy emitted existing warnings including argument counts on two untouched functions in turn.rs. Desktop translations checked 1,218 keys across eight locales. Vitest passed 107 tests in 16 files.

Desktop workspace reported 462 passed, 13 ignored, zero failures plus the standalone process and WebSocket suites. Desktop strict Clippy, format and TypeScript checks passed. The standalone ACP fixture exercises actual wire delivery of both retry events and checks the order of completed text blocks. The direct Codex test checks terminal error preservation.

## GUI runs

Used freshly built binaries and web assets. The temporary drivers below are local evidence, not installed dependencies. Headless Chromium used a local Desktop server with isolated state. The separate nonactivating WebKit panel used agent-desktop accessibility actions, checking the panel was unfocused. It used a DOM input event for the folder name. No interaction with an existing Aster window.

```sh
# From apps/desktop
export CHROME_PATH="$(find "$HOME/Library/Caches/ms-playwright" -name 'Google Chrome for Testing' -type f | head -1)"
ASTER_SMOKE_TLS_PROXY=1 TMPDIR=/tmp node apps/web/scripts/smoke.mjs
swiftc /tmp/issue381/axbot/Live.swift -o /tmp/issue381/axbot/AXAster
python3 -u /tmp/issue381/axbot/issue385.py "$PWD/../../target/debug/aster-acp"
for driver in /tmp/desktop385/check /tmp/desktop385/retry /tmp/desktop385/provider /tmp/issue381/legacy /tmp/spirit-deep/combo; do
  node "$driver.cjs" "$PWD/../../target/debug/aster-acp"
done
```

The drivers launched a temporary copy of aster-client with serve --port 0 and the rebuilt ACP. A stale extra spirit driver timed out finding the edit button using the former heading hierarchy. The current combo driver passed the task, conversation, avatar and deletion scenario. The repository smoke covered 13 file previews, folder creation, browser conversations and TLS reverse-proxy behavior.

Two additional headless runs used `node /tmp/aster-final-e2e/task.cjs <playwright> <fresh-websocket-fixture>` and `node /tmp/aster-final-e2e/market.cjs <playwright>`. Eight scheduling modes, invalid cron retention, list filters and task operations passed. Skill pagination, install, use, slash integration and connector detail, invalid import, batch save, configuration and removal passed.

## Windows

4090, Windows 11 x64 build 22631.4890. Desktop Rust 1.98.1 and ACP Rust 1.97.1. Used isolated source exports under D:/tmp/spiritdeep. The temporary acp385.ps1 rebuilt ACP from the previous parent build inputs with the current crates/code/acp/src overlaid. The temporary ui.ps1 extracted the Desktop working tree, installed frozen dependencies and built the renderer and native binaries. The client ran in serve mode. The UI used headless Chrome in the interactive user session with hidden subprocesses.

```powershell
cargo build --locked --release -p aster-acp --bin aster-acp
pnpm.cmd --dir apps/web build
cargo build --locked -p aster-cli --all-features --bin aster-client -p aster-desktop --bin Aster
powershell -NoProfile -NonInteractive -File run.ps1 issues
powershell -NoProfile -NonInteractive -File run.ps1 final385
```

Both checkwin.cjs and retrywin.cjs exited zero. Confirmed HTTP 400 error wrapping and exact copy, archive, re-add, restart and two interrupted request paths with a successful third response. Inspected the Windows retry screenshot. The first independent repository smoke run timed out waiting for Chromium to expose its temporary port. On retry the new multiline check identified Windows clipboard CRLF conversion. The diagnostic contained 299 characters, and the Windows clipboard returned 300 with codes 13 and 10 at the line boundary. The final smoke assertion checks the complete string with native line endings and unchanged timeouts. A later Windows run reported EBUSY while removing the freshly selected test directory. The smoke driver now retries only that Windows error with the existing bounded wait and uses nonrecursive removal. The final unmodified repository smoke command exited zero on both platforms. All four groups passed on each OS, including the clipboard, directory cleanup and TLS checks.

## Bounded model checks

```sh
cd specs/tla
for mod in Desktop*.tla Acp*.tla; do
  name=$(basename "$mod" .tla)
  /tmp/aster-tlc-runtime/Contents/Home/bin/java -Xmx768m -XX:+UseParallelGC -cp "$HOME/.cache/model-check-design/tla2tools-1.7.4.jar" tlc2.TLC -workers 2 -metadir "$(mktemp -d)" -config "$name.cfg" "$mod"
done
```

TLC finished 12 models without invariant or temporal-property violations. Totals across independent graphs were 1,559,209 generated and 84,400 distinct states. DesktopProjectShelf explored 576 distinct states with one project, three history states and toggled visibility. DesktopRetry explored 90 distinct states with up to four attempts and one representative text chunk per attempt. It checks prior row immutability, interruption classification and terminal diagnostics. An initial model mixed string and numeric row tags. Uniform numeric tags fixed that TLC evaluation error. Other models cover ACP, folder creation, provider recovery, scheduling, spirit navigation, startup and workspace behavior.

## Explicitly not claimed

No exhaustive reproduction of closed issues, real third-party editor activation, live provider outage, all Codex versions, Linux runtime, packaged installer, release or proof that the implementation refines the bounded models. No change to the user's running app, GitHub issues, branches or release channels.
