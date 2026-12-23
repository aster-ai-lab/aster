# Selection actions in both desktop applications

macOS arm64 (Darwin 27.2.0), Bun 1.4.4, Node 26.13.1, Rust 1.97.1, Python 3.12.16. Playwright ran headless Chromium with the Windows UI flag in each application's Office fixture. Each test used an isolated profile, a project path containing a space and Chinese text, and the local client built from this checkout.

Both clients passed type checking and locale checks with 1,496 keys in eight languages each. The shared Office package built successfully. Both client diffs and the package diff passed whitespace checks.

All 16 checks passed. Eight at 550 px verified that no quick action was present before selection and that the selected controls fit within the viewport without horizontal overflow. Eight at 1,200 px verified that the preset focused and filled the suggestion input, the user sent the request, and the on-disk file was unchanged up to review. The test accepted the suggestion, saved and reopened the file bytes for these checks.

| Format | Preset | Readback |
| --- | --- | --- |
| DOCX | Make concise | Only the second of two identical paragraphs changed. The third stayed intact. |
| Markdown | Translate | Entire file matched expected bytes including CRLF and fenced code. |
| XLSX | Clean data | Cell A1 contained the reviewed value. |
| PPTX | Tighten headline | Slide 1 text contained the reviewed title. |

## Commands

From the repository root with the existing browser and web driver installations and OFFICE_LIVE unset, run the following in Bash. The harness launches each freshly built aster-client with `serve --port 0`, reads its loopback login in memory and terminates the server afterward.

```bash
set -e
(cd packages/office && bun run build)
git diff --check packages/office
export PLAYWRIGHT_BROWSERS_PATH=$PWD/target/k-dev/pw-browsers
d=$(mktemp -d)
for a in desktop work; do
  export D=$PWD/apps/$a T=$d/$a
  git -C "$D" diff --check
  (cd "$D" && pnpm --dir apps/web check:i18n && pnpm --dir apps/web typecheck)
  mkdir -p "$T"
  (cd packages/office && node --input-type=module <"$D/apps/web/scripts/office/fixtures.mjs")
  (cd "$D/apps/web" && node --input-type=module -e 'import { build } from "vite";await build({build:{outDir:process.env.T+"/dist",emptyOutDir:true,rolldownOptions:{input:"scripts/office/index.html"}}})')
  (cd "$D" && cargo build --locked -p aster-cli --all-features --bin aster-client)
  target/k-dev/web-driver/bin/python -B docs/evidence/desktop/2026-12-23-selection-toolbar/toolbar.py "$a" "$T"
done
```

## Explicitly not claimed

The Office fixture simulates the model response. This run does not establish provider availability, native WebView behavior, the main composer integration, every preset, batch review, or formal verification.
