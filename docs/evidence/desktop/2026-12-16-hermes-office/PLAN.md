# Office preview AX test plan

Run on a Chinese macOS desktop with an isolated HOME, fresh renderer and server, bundled ACP and loopback model fixture. Leave the language unset. Use only agent-desktop semantic AXPress operations scoped to the test window. Never synthesize pointer input or activate the window. Sample the foreground app, panel key state and pointer throughout the run. Stop on activation. Compare the accessibility tree with the active drawer and a visual capture after each step. For an occluded panel, finish the drawer entrance animation before capture. Ignore stale compositor screenshots in favor of a new WKWebView viewport export. Scope all file changes to temporary fixtures.

| ID | Action | Required visible result |
|---|---|---|
| 01 | Send the local fixture prompt | Chinese UI from system locale and clickable file references |
| 02 | Open report.docx | Centered red title, two table cells and Chinese text |
| 03 | Open sheet.xlsx | Blank A–C, D1 General numeric, D2 12000 |
| 04 | Open ledger.xlsx | First sheet has C3 text 00123 |
| 05 | Select 汇总 | Cached formula result 123 |
| 06 | Select 空表 | Localized empty state and sheet controls remain usable |
| 07 | Return to 明细 | C3 still reads 00123 |
| 08 | Open deck.pptx | Slide 2 XML appears first per manifest, previous disabled |
| 09 | Press 下一页 | Second slide and last-page count, next disabled |
| 10 | Press 上一页 | First slide and first-page count restored |
| 11 | Open broken.docx | Localized invalid document message and retry |
| 12 | Replace fixture with valid DOCX and press retry | Formatted report replaces the error |
| 13 | Open large.xlsx | Size limit notice and retry, no table |
| 14 | Select original report tab | Report restored in active panel |
| 15 | Replace report content and refresh | New title visible, old title absent |
| 16 | Close report tab | Tab removed, workspace still usable |
| 17 | Reopen report from chat | Updated title, no duplicate tab |

## Reproduction

Use a macOS machine with Simplified Chinese as the first language. Run from the parent checkout with Desktop web dependencies, a bundled ACP in the release app, and agent-desktop installed with Accessibility and Screen Recording permission. Set AGENT_DESKTOP to the executable if it is outside PATH. The command creates a fresh directory in apps/desktop/target and prints its path.

```sh
(cd apps/desktop && pnpm --dir apps/web build && cargo build --locked -p aster-cli --all-features --bin aster-client)
python3 -Bu docs/evidence/desktop/2026-12-16-hermes-office/ax/run.py
```

The runner seeds the draft with a DOM input event and serves synthetic model responses through the bundled ACP. All 17 interactions use agent-desktop. Each step checks the result independently of the AXPress delivery status. Inspect NN.png, snap-NN.pdf and NN-action.json in the output directory. Raw snapshots remain local. The tests label the result PASS after checking the active DOM and accessibility state. Image review is manual. Pointer coordinates and foreground PID are sampled relative to their initial state at a nominal 50 ms interval. Changes by a user can also affect the counts.

Run with `--tabs` for cases 01–03 and 14–17 in the two-tab layout. Run with `--overflow` to open all six files, scroll the tab strip to the original report and select it. With neither option the runner attempts the entire sequence.
