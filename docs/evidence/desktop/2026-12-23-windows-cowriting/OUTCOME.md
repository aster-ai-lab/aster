# Windows Office co-writing

The original Windows platform branch hid Edit on DOCX, XLSX and PPTX. Both clients reproduced this in Windows 11 x64 build 22631, WebView2 155.0.4283.62. The direct editor passed the native file round trips before the gate was removed. Local workspace and writable relative path checks remain.

A separate production failure was visible only when running ACP. The user message, reasoning and completed answer shared the live ACP turn ID. The successful end carried a persisted fork boundary and its matching end item ID. The chat displayed the correct proposal while review reported no suggestion. The Office reviewer now checks the native terminal ID convention for the built-in agent and verifies the live content belongs to one successful turn. Tool calls, mixed or cancelled turns, stale replies and mismatched proposal IDs remain inadmissible.

## Checks and results

For each of apps/desktop and apps/work on macOS arm64, with the current renderer and local companion:

- `pnpm --dir apps/web build` included TypeScript checking. `pnpm --dir apps/web test` passed 221 tests per client.
- `cargo build --locked -p aster-cli --all-features --bin aster-client` passed. The production browser driver launched each fresh binary with `serve`.
- The Office fixture used the Vite input and synthetic files from `apps/web/scripts/office/test.sh`. `node scripts/office/run.cjs workspace` passed once per app with a fresh fixture directory and Chromium. The harness now provides a full-height flex parent, as the standalone sheet otherwise had a zero-height canvas.
- `just desktop-shared-check` passed for 55 shared files and both identities. `python3 -B tests/desktop_shared.py` passed four tests. Both client diffs passed `git diff --check`.

## Native Windows workspace

The initial CLI cross-link failed on duplicate dynamic and static CRT symbols. The following invocation selected the static CRT for the CLI. Both builds succeeded with a linker warning about unavailable debug symbols.

```sh
export RUSTFLAGS="-C force-unwind-tables=yes -C target-feature=+crt-static -C link-arg=/DEFAULTLIB:ucrt.lib"
cargo xwin rustc --locked --release --target x86_64-pc-windows-msvc -p aster-cli --all-features --bin aster-client -- -C link-arg=/NODEFAULTLIB:ucrt.lib
```

Each Windows client served the rebuilt Office harness via `ASTER_WEB_DIR` and `serve --port 0` in an isolated directory. A dedicated WinForms WebView2 instance used an isolated profile and the Windows platform marker. Playwright attached over a loopback CDP tunnel. Opening the Office harness with `workspace=windows` used the real workspace and Windows file APIs. The harness simulated only the agent response, verifying that the outgoing prompt matched the visible prompt.

Both apps passed all four cases, eight native workspace round trips in total. Open preview, click Edit, select the target, request a suggestion, inspect and apply Reviewed, save, navigate away and load again. The final files were copied back for independent readback with [verify.py](verify.py).

| File | Verified outcome |
| --- | --- |
| DOCX | Only the second paragraph changed. The first and third were preserved. |
| XLSX | A1 changed. B1, A2 and B2 were preserved. The writer added default calculation settings and an xl/ directory entry, and normalized workbook XML whitespace. |
| PPTX | Only slide 1 XML changed. Reopening displayed the new slide text. |
| Markdown | Only the selected phrase changed. CRLF and fenced code were preserved. |

## Chat and ACP

The [chat driver](../2026-12-23-e2e-office/office_e2e.py) ran once per product in each of two environments, four passes. In the WebView2 case the production UI ran on Windows with a loopback tunnel to the macOS client and ACP. The model endpoint was a local scripted fixture. The other two runs used headless Chromium on macOS. The fixture exercised native Office tools, approval and tool receipts, Chinese inline links for all three Office files, then DOCX selection, proposal review, human editing, save, reopened preview and XML readback. Before accepting the proposal, the driver compared the original file bytes and the paragraph excluding review widgets.

```sh
export PLAYWRIGHT_BROWSERS_PATH="$PWD/target/k-dev/pw-browsers"
for app in desktop work; do
  for win in 0 1; do
    OFFICE_TEST_APP="$app" OFFICE_CHAT_LINKS=1 OFFICE_WINDOWS_PREVIEW="$win" OFFICE_WEBVIEW2="$win" \
      target/k-dev/web-driver/bin/python -B docs/evidence/desktop/2026-12-23-e2e-office/office_e2e.py
  done
done
```

WebView2 runs require a dedicated test page on forwarded CDP port 19386 and a reverse loopback forward of 19403 to the local service. Test processes, tunnels and the remote temporary directory were removed.

## Explicitly not claimed

No release, installed Tauri application, Windows ARM64, external paid model, Microsoft Office interoperability or arbitrary complex document fidelity was tested. The production ACP integration and native Windows file service were verified in separate runs.
