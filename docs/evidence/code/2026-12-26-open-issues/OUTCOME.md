# Aster issue verification on 2026-12-26

## Desktop and Work

The base revision was a24ecc6ea. Both submodules already contained local changes. The pre-existing hosts and renderers were built from this checkout earlier the same day. The tests used separate temporary profiles and synthetic credentials, a disposable local model and the real client services. The navigation suite used mock data. The host and renderer hashes for each timer run are in the reports below. These tests do not certify a particular installer.

| Issue | Evidence | Outcome |
| --- | --- | --- |
| [410](https://github.com/aster-ai-lab/aster/issues/410) | [UI checks](accounts410.py), [runs](reports/accounts410.txt), [in-flight revocation](reports/revocation410.txt) | The two updated settings renderers listed two Cursor and one Quark model with no explicit import flag, ignored a configured Grok lookalike, hid imported accounts after blocking and after restarting, and restored trusted imports only after explicit re-enabling. The original ACL and mock account files stayed byte-identical. Each app passed seven unit tests, type checking and a production build. The service test retained a paused queue and sent the queued item once on resume. |
| [413](https://github.com/aster-ai-lab/aster/issues/413) | [Desktop](codex-413/desktop.json), [Work](codex-413/work.json), [driver](codex-413/run.mjs) | Each real host forwarded the original Chinese text in two turns. Two English command outputs and a context-compaction notification preceded the follow-up. Exactly one Chinese answer appeared in history. The compiled Codex app-server fixture supplied that answer. A separate attempt with Codex CLI 0.180.0 stopped before the first turn at model/list with JSON-RPC -32600 during managed preference synchronization. |
| [416](https://github.com/aster-ai-lab/aster/issues/416) | [Two clients](reports/connector416.txt) | Both selected a local skill, hid the disabled connector, listed a service before the first message, selected a tool, executed a local stdio MCP call and rendered the response. |
| [419](https://github.com/aster-ai-lab/aster/issues/419) | [macOS](reports/timer419.txt), [Windows 11 x64](reports/windows419.txt) | After canceling one draft, each client explicitly saved exactly one task. The checks covered source, due time, pause, host restart, list, edit, resume, real automatic execution, advancement of next run and deletion. Each profile delivered the scheduled prompt exactly once. The clock ran normally. |
| [420](https://github.com/aster-ai-lab/aster/issues/420) | [Edge](reports/edge420.txt), [WebView2](reports/webview420.txt) | Windows 11 build 22631 and Edge 155.0.4283.62 passed 20/20 checks. The two groups contained 63 and 58 steps. The checks covered focus, first and last navigation, local collapse, keyboard access and other groups at 1360 and 380 px. All 14, 15, 53 and 53 unique resources matched their local build hashes. The WebView2 environment reported the same runtime version. Controller creation never called back in non-interactive Session 0. |
| [421](https://github.com/aster-ai-lab/aster/issues/421) | [Restart test](reopen421.py), [six runs](reports/reopen421.txt) | On a new draft, sending `/mcp` generated a local result with zero model calls. After an ordinary message and a full service restart, the same thread offered a single command, no non-execution warning and a fresh local receipt without another model request. One initial Desktop attempt timed out waiting for the connector option during setup. With the original five-second assertion, both clients passed three consecutive repetitions. |

The scheduled task check used an hourly chat draft and changed it to every minute after persistence. The first two columns below measure elapsed time between saving and the visible task heading. The last two measure the scheduler wakeup delay relative to its stored due time. The scheduler polls every ten seconds.

| Platform | Desktop save | Work save | Desktop trigger | Work trigger |
| --- | ---: | ---: | ---: | ---: |
| macOS arm64 | 272 ms | 937 ms | 1,306 ms | 5,464 ms |
| Windows 11 x64 | 134 ms | 1,020 ms | 5,086 ms | 4,901 ms |

## Reproduction

Run from the repository root with the pinned toolchain, initialized submodules and a matching local K ACP. The host build used `python3 scripts/kact/local.py desktop --build-only` and the analogous Work build, followed in each submodule by `cargo build --locked --offline -p aster-cli --all-features --bin aster-client`. The Codex fixture is the test executable from each app's `aster-agent-codex` crate. The browser tests require Playwright, Chromium and the Rust compiler for the temporary stdio connector. Set `TEST_ACP` to the absolute path of the ACP and `ISSUE_BUILD` to a fresh absolute scratch directory.

```sh
export D=docs/evidence/code/2026-12-26-open-issues
export PREV=docs/evidence/desktop/2026-12-25-release-083
export PYTHONPATH="$PWD/scripts/kact:$PWD/$PREV"
export TEST_CONFIRM=0
mkdir -p "$ISSUE_BUILD/bin" "$ISSUE_BUILD/tmp"
export TMPDIR="$ISSUE_BUILD/tmp"
node "$D/codex-413/run.mjs"
for app in desktop work; do
    web="apps/$app/apps/web"
    host="apps/$app/target/debug/aster-client"
    pnpm --dir "$web" test src/lib/subscriptions.test.ts
    pnpm --dir "$web" typecheck
    pnpm --dir "$web" exec vite build --outDir "$ISSUE_BUILD/render-$app"
    python3 -B "$D/browser.py" "$D/accounts410.py" "$app"
    node docs/evidence/desktop/2026-12-24-issue-e2e/service.mjs "$host" "$TEST_ACP"
    python3 -B "$D/browser.py" docs/evidence/code/2026-12-25-k-client-e2e/desktop.py mcp "$app"
    python3 -B "$D/browser.py" "$D/reopen421.py" "$app" "$TEST_ACP" dispatch
    python3 -B "$D/browser.py" "$D/timer419.py" "$app" --agent "$TEST_ACP" --host "$host" --web "$web/dist"
    pnpm --dir "$web" exec vite build --mode mock --outDir "$ISSUE_BUILD/mock-$app"
    python3 -B "$D/browser.py" "$PREV/navigation.py" "$app" "$ISSUE_BUILD/mock-$app"
done
```

The [browser wrapper](browser.py) starts a fresh single-process Chromium for each page and restricts network requests to loopback. The original multiprocess attempt could not register Mach ports. Closing a page in single-process mode originally caused a second page creation to fail. The timer and navigation tests passed after restarting the browser between pages. The [timer extension](timer419.py) preserves the original host restart and checks one automatic execution.

For Windows, use an isolated temporary directory with `aster-acp.exe`, the folders `desktop` and `work` with `aster-client.exe` and their production `web/index.html` plus assets, the local Playwright driver package at `pw`, and [runner.py](windows/runner.py) with [timer.cjs](windows/timer.cjs) in the directory root. Keep the original paths of `.kact/products.json`, `scripts/kact/{replay,toolchain}.py` and the [task fixture](../../desktop/2026-12-25-release-083/task419.py). Run `python -I -X utf8 -u runner.py` there with Python 3.12, Node 26, Edge and Windows PowerShell. The test checks the executable path of the actual child process. The Windows archives were SHA-256 checked before extraction and the temporary directories removed afterward.

## Long execution groups on Windows

The [second Windows run](reports/large420.txt) exercised **123 steps in one group** alongside 58 in another, exceeding the reported 70. The two isolated copies matched 467 Desktop inputs and 470 Work inputs before the mock-only change. In each copy change the shot loop limit in `apps/web/src/mock/fixtures.ts` from 40 to 60. In a temporary copy of [navigation.py](../../desktop/2026-12-25-release-083/navigation.py) change the two expected counts of 63 to 123 and the logged total of 121 to 181. Preserve all other assertions. Rebuild each mock with the Vite command above. Call `navigation.check` with Playwright connected over CDP to a fresh Edge profile and the local mock origin, at 1360 px in English light mode and 380 px in Chinese dark mode.

Both products passed all five assertions in each configuration, 20/20 in total. The controls stayed within their group. Clicking the first-step control, using the keyboard to reach the last step and collapsing from the middle or last step preserved focus and left the adjacent group intact. No unexpected network requests occurred. This exercises the Windows renderer in Edge. The installed WebView2 shell remains untested.

## Kylin compatibility and issue [411](https://github.com/aster-ai-lab/aster/issues/411)

The [native packaging guide](../../../desktop-kylin-native.md) now matches the per-architecture K companion checks. Four archived 0.8.3 Flatpaks yielded 42 matching payloads. Both Linux ACP checks rejected those older builds with `Source closure mismatch` against the current sources. Repackaging them would not qualify this revision.

The static x86_64 browser client built from the local Desktop snapshot with 20 verified Office assets and SHA-256 `9b884eb44e1b71c4fad964e793c00e576ee57b83d4573f4ebaa1bdfd48fea1ea`. An [Ubuntu 24.04.5 guest](reports/linux411.txt) ran local login, nine K recovery cases, and two [browser runs](reports/browser411.txt) with a fixture and a Linux K ACP using a loopback model. Both retained Chinese input and replies across reloads and a service restart. The guest and its test inputs were local snapshots. These results cover the browser client on Ubuntu. Kylin V10 SP1 2503 graphical startup and recovery remain unverified. No candidate was released.

```sh
python3 -B tests/desktop_kylin_native.py
python3 -B tests/kylin_input_method.py
bash -n scripts/build-desktop-kylin.sh
bash -n scripts/package-desktop-kylin.sh
python3 scripts/build-desktop-acp.py linux-x64 --verify
python3 scripts/build-desktop-acp.py linux-arm64 --verify
```

## Explicitly not claimed

There is no claim of per-client history or skills isolation, OS sandboxing, real-account access, language guarantees from GPT-6.3, specific third-party services such as Zotero or 12306, import of pre-existing operating system tasks, delivery of OS notifications or an interactive installed WebView2 session. The Windows browser exercised the native services through Edge. No release was published.
