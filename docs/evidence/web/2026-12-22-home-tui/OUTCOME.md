# Aster homepage and terminal showcase

The homepage links to four sections with original inline SVG artwork.
The shared page controls, backgrounds and galaxy use a grayscale palette.
Product illustrations use blue, teal and orange. The screenshots retain their
source colors. With JavaScript, the desktop step controls replace the static
list in the copy column and announce the current step.
The TUI opens on the second tab with the [Rust example](screens/tui.png).
All five panels pair a selectable example with an unmodified terminal capture.

## Capture

On macOS arm64, `target/debug/aster --version` reported 0.6.0 (426356061891).
A disposable macOS Terminal launcher timed out. The capture used a Python PTY
and the workspace's xterm.js 6.0.0 terminal emulator instead. The temporary
driver adapted the [local provider fixture](../../code/2026-12-02-tui-recovery-acceptance/terminal_replay.py)
with a deterministic Chinese reply containing a Rust test for case-insensitive
filename search. The local model names were Demo and Code.

- `python3 /tmp/aster-tui-shots/ptyshot.py target/debug --output /tmp/aster-tui-shots`
  started the fixture and the paired Aster and ACP binaries with an isolated
  profile, a temporary search-cli workspace, TERM=xterm-256color and
  COLORTERM=truecolor. The profile specified the tokyonight UI theme.
- The child command was `target/debug/aster --no-plan --fullscreen --model mock/gpt`
  with 88 columns and 26 rows. Captured startup, the reply to the prompt shown
  on the second tab, then /model, /context and /resume with Escape in between.
- `python3 -m http.server 7112 --bind 127.0.0.1 --directory /tmp/aster-tui-shots`
  served the raw PTY stream to xterm.js. Used `agent-browser --session tuicolor set viewport 954 546`,
  `reload` and `screenshot` for each of the five states. No recoloring or
  reconstructed terminal UI. The temporary driver and server are outside the site.

## Verification

macOS arm64, Node v26.13.1. Website commands ran from apps/web.

- `node --test tests/home.test.cjs` passed 18 of 18 including byte comparisons
  of the five published terminal images against the captures in screens/.
- `npm run dev -- --host 127.0.0.1 --port 7103` and
  `agent-browser --session consistency open http://127.0.0.1:7103/`.
  Inspected the light desktop at 1440 pixels and dark mobile at 375 pixels.
  Confirmed the colored icon stroke, black selected tab, unfiltered product
  images and grayscale canvas. With `set viewport` and `eval`, all ten tabs
  were selected at 320, 375, 520, 768, 981 and 1280 CSS pixels during layout
  verification. No horizontal overflow in the document, panels or controls.
- `npm test` passed 23 Python and 111 Node tests during the layout update.
  After the final palette change, `npm run check` built 222 pages, validated
  279 public files and verified 8 download links. The focused 18 homepage
  tests also passed against that final build.
- `git diff --check -- apps/web` from the repository root passed.

## Explicitly not claimed

No deployment, terminal source changes, external model calls, real-device
browser coverage, execution of the example Rust test or live installer checks.
