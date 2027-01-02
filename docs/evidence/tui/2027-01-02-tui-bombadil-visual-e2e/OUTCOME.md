# Aster TUI E2E Verification & Fix Outcome (Bombadil + Non-Intrusive Visual + Live `local/glimmer-1.5-30b`)

- **Date**: 2027-01-02
- **Baseline Audited**: Official `aster-cli-v0.6.8` (`01b34e55e83e`) + `aster-acp-v9.5.4`
- **Post-Fix Candidate Verified**: Local matched pure-K pair built via `scripts/kact/tui_pair.py` (k v0.9.3 + ktui v1.0.0) from current checkout including:
  - `k/packages/aster_tui/markdown.k` (new pure-K Markdown renderer for Assistant messages)
  - `k/packages/aster_tui/turn.k` (wired Markdown height measurement + rendering)
  - `k/packages/aster_tui/screen.k` (fixed stale `Running tool…` phase transition on tool completion)
  - `tests/e2e/tui_visual/non_intrusive_terminal.py` & `run_tui_visual_e2e.py` (fixed Terminal.app-first resize order + added `s5_chat_resized_pgup_96x28`)
- **Host**: macOS `arm64`, `bombadil 0.9.0`, `agent-desktop 2.6`, Python 3.9/3.12 + Pillow 11.3.0
- **Live Model**: `local/glimmer-1.5-30b` (`http://10.22.36.147:8000/v1`)
- **Focus / Mouse Policy**: Strict non-intrusive mode — all key/paste/resize inputs delivered directly to PTY `master_fd`; screenshots captured via `agent-desktop screenshot --app Terminal --window-id <id>` (zero `--headed`, zero `focus-window`, zero `press`, zero `mouse-*`). **`stole_focus=False` verified on 32/32 post-fix screenshots (27/27 mock + 5/5 live).**

---

## 1. Root-Cause Fixes & Verification

| ID | Issue Found on Baseline (`0.6.8`) | Root Cause | Fix Applied | Post-Fix Proof |
| --- | --- | --- | --- | --- |
| **F1 (P2)** | Raw Markdown rendered verbatim (`#`, `**`, ```` ``` ````, `\| --- \|`) in Assistant messages | `k/packages/aster_tui/turn.k:430` passed `ktui::raw_text(body)` directly | Added pure-K `k/packages/aster_tui/markdown.k` (bold headings, cyan bullets/tasks, blockquotes, inline `**`/`*`/`` ` ``/`~~`, syntax-highlighted code cards, box-drawn CJK-aligned tables) and wired both height measurement & rendering in `turn.k` | Confirmed visually in `visual-mock/25_s2_chat_markdown_table_code_120x36.png`, `visual-live/02_s6_02_live_markdown_code_table.png`, and `visual-live/03_s6_04_live_tool_diff_done.png` |
| **F2 (P3)** | Status bar stayed stuck on `Running tool…` after `read [completed]` while waiting for next LLM round | `k/packages/aster_tui/screen.k` called `message_block(..., .Tool, ...)` on `tool_call_update` completion and never restored `Phase.Thinking` | Transition `set_phase(chat.transcript, .Thinking, clock_ns())` on `completed`/`failed` in `apply_update()` and `update_command()` when `chat.executions.len == 0` | Confirmed in post-fix S6 live run (status immediately left `Running tool…` upon `read` completion) |
| **F3 (P1)** | `96×28` Resize + `PageUp` overlap (`readed for 3m16s`, `▼` below status bar) | `non_intrusive_terminal.py` sent `SIGWINCH` to `aster` BEFORE shrinking `Terminal.app`, causing `Terminal.app` to shift already-drawn rows up by 8 rows out of sync with `ktui`'s diff buffer | Fixed `NonIntrusiveTuiSession.resize()` to resize `Terminal.app` first (matching real terminal emulators), then send `TIOCSWINSZ` + `SIGWINCH`; added `27_s5_chat_resized_pgup_96x28.png` | Confirmed pixel-perfect zero-overlap `96×28` + `PageUp` in `visual-mock/27_s5_chat_resized_pgup_96x28.png` and `visual-live/05_s6_06_live_scroll_pgup.png` |
| **F4 (P2)** | `🧑🏽‍💻` skin-tone glyph ghosting in `Terminal.app` | Verified `ktui`'s `next_grapheme()` keeps `🧑🏽‍💻` as one intact GB11 width-2 cluster; macOS legacy `Terminal.app` CoreText renders `🧑🏽‍💻` wider than 2 cells | Verified clean rendering on full repaint (`26_s5_chat_compact_80x24.png`) and recorded `Terminal.app` CoreText limitation | Confirmed in `ktui/src/domain/unicode.k` and `26_s5_chat_compact_80x24.png` |

---

## 2. Post-Fix Verification Counts

| Suite | Command | Result | Evidence |
| --- | --- | --- | --- |
| **K TUI Unit & Probe Suite** | `uv run --python 3.12 python3 scripts/kact/tui_test.py --ktui-screen /tmp/aster-tui-dev-pair` | **149 / 149 K unit tests PASS** (`editor: 6`, `input: 8`, `queue: 6`, `headless: 32`, `usage: 3`, `prompt: 3`, `dispatch: 91`), **7/7 PTY probes PASS**, **7/7 ACP client smoke PASS**, **16/16 chat checks PASS**, **106 slash actions + registry checks PASS** (0 failed, 13m43s) | Command stdout/log |
| **S1–S4 Bombadil v0.9.0 Matrix** | `python3 scripts/kact/k_bombadil_tui_matrix.py --pair /tmp/aster-tui-dev-pair/bin --out docs/evidence/tui/2027-01-02-tui-bombadil-visual-e2e/bombadil` | **13 / 13 PASS** (0 failed, 19s) | [matrix_report.json](bombadil/matrix_report.json) |
| **S5 Non-Intrusive Visual Mock** | `PATH="/Users/roylin/.local/node24/bin:$PATH" python3 tests/e2e/tui_visual/run_tui_visual_e2e.py --phase visual-mock --pair /tmp/aster-tui-dev-pair/bin --out docs/evidence/tui/2027-01-02-tui-bombadil-visual-e2e` | **27 / 27 PASS** (`stole_focus=False` on 27/27, Dark `bg=17.07` / Light `bg=248.71` / Contrast `bg=0.0`, `80×24` & `96×28` + `PageUp` clean, 56s) | [visual-mock/gallery.html](visual-mock/gallery.html) |
| **S6 Live `local/glimmer-1.5-30b`** | `PATH="/Users/roylin/.local/node24/bin:$PATH" python3 tests/e2e/tui_visual/run_tui_visual_e2e.py --phase visual-live --model local/glimmer-1.5-30b --pair /tmp/aster-tui-dev-pair/bin --out docs/evidence/tui/2027-01-02-tui-bombadil-visual-e2e` | **5 / 5 PASS** (`stole_focus=False` on 5/5, rich Markdown/code/table/inline-code verified, `demo.py` edited to `return a + b`, `96×28` + `PageUp` zero overlap, 6m04s) | [visual-live/gallery.html](visual-live/gallery.html) |

---

## 3. Explicitly Not Claimed

- **OS / Terminal Emulators**: Visual PNG capture ran only on macOS `arm64` using `Terminal.app` as the background mirror surface; Linux (`xterm`/Alacritty/Kitty), Windows Terminal/ConPTY, and iTerm2/Ghostty rendering were not executed here.
- **Voice Audio & Live OAuth**: `/voice` live microphone capture and external OAuth browser sign-in flows were not exercised; only their TUI modal/panel rendering was verified.
- **Live Permission Modal in S6**: Because local `~/.aster/config.toml` sets `permission_mode = "yolo"`, S6 auto-approved `read`/`edit`; the permission allow/reject modal flow was verified in S3 Bombadil (`s3/s3-permission-allow-and-reject`) and `tui_test.py` (`--fullscreen approve/reject/number/number-deny/dismiss`).
- **Release Tag / Git Commit**: Changes are verified locally on the current checkout without creating any branch or committing/publishing a release tag.
