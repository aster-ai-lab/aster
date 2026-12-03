# Shared Goal chrome in native TUI modes

The frozen pair from source `d8acffccac8d05b20001c9912daaddcde1f088c3` passed all three modes in a single native PTY run on macOS ARM64. The synthetic provider held a real verification child open while the driver exercised the Goal chrome, then returned a Chinese response and let the parent reach a blocked Goal. [Checks](candidate/checks.json) · [Run log](candidate/run.log)

| Mode | Live Goal at 140×42 and 68×18 | Interaction |
| --- | --- | --- |
| Fullscreen | `[Goal active]` appeared once while Tasks were visible. `[Goal active 0/2]` appeared once after collapse, including at 68×18 and after returning to wide. The child activity and stop control remained visible. | A real SGR mouse click focused Tasks, Ctrl+T collapsed them, and a second chip click reopened and focused the same list. [Focused Tasks](candidate/fullscreen-tasks-focused.txt) · [Collapsed narrow](candidate/fullscreen-active-narrow.txt) |
| Inline `--no-alt-screen` | The same chip, count and child activity appeared at both sizes. The raw terminal stream confirmed it stayed outside the alternate screen. | The same pointer and keyboard controls worked in the inline viewport. [Reopened Tasks](candidate/inline-tasks-mouse-reopened.txt) · [Collapsed narrow](candidate/inline-active-narrow.txt) |
| Minimal `--minimal` | `[Goal active 0/2]` shared the existing activity row at both widths. The narrow row retained the Chinese child label and elapsed time. | The Goal remained visible through resize using the existing Minimal status row. [Wide](candidate/minimal-open-wide.txt) · [Narrow](candidate/minimal-active-narrow.txt) |

The visible live region contained no duplicate routine Goal report. Each mode rendered the explicit `/goal status` heading, `Completed 0 of 2 steps.`, its blocking reason and both original Chinese checklist labels without the special rail or percentage bar at 140×42 and 68×24. [Fullscreen checklist](candidate/fullscreen-explicit-status-narrow.txt) · [Inline checklist](candidate/inline-explicit-status-narrow.txt) · [Minimal checklist](candidate/minimal-explicit-status-narrow.txt)

The prior frozen 0.4.11 pair, build ID suffix `e54c4ce7d8806b236b8c2882e4d9434bc46b2141`, showed the active child and Chinese todos in Minimal without a Goal chip. Its explicit status still drew a percentage bar; the fullscreen version also drew a rail. [Previous Minimal activity](before/minimal-open-wide.txt) · [Previous fullscreen status](before/fullscreen-explicit.txt) · [Previous Minimal status](before/minimal-explicit.txt)

## Verification

- Paired versions `aster` 0.4.11 and `aster-acp` 9.3.10. Shared build ID `aster-cli-pair-v1:3e0e0363897a6c4b0936bb3b6ec2f9fd7dea0215:aarch64-apple-darwin`.
- `TMPDIR=target/issue-scratch/goal-ui-pty/tmp python3 -B target/issue-scratch/goal-ui-pty/replay.py <frozen-pair> target/issue-scratch/bin/vt docs/evidence/code/2026-12-03-tui-shared-goal-chrome/candidate` exited zero. The replay uses the existing Goal provider and VT decoder, with a disposable profile and workspace per process. [Replay driver](replay.py)
- Earlier driver runs treated a contiguous CJK byte sequence in styled ANSI and a literal `turn` prefix at 68 columns as requirements. The final driver validates decoded CJK text and the actual child label and timer. The candidate binary stayed fixed across all attempts.

## Exact release source

The same driver passed all three modes once on `3ea07858d1118eb9ff80bc266b26c1032ed5ff7c`, which adjusts only the visible URL assertion in `scrollback/render_tests.rs` after the previous candidate. The build reports `aster 0.4.11 (3ea07858d111)` and `aster-acp` 9.3.10, with shared build ID `aster-cli-pair-v1:b45daba45ded5795dbb7af565cebd71bac8c49d4:aarch64-apple-darwin`. Both binary SHA-256 checks passed. The separately recorded frames retain the same mouse/keyboard interactions, width checks, Chinese content, and explicit blocked checklist. [Exact-source checks](release-source/checks.json) · [Run log](release-source/run.log) · [Binary hashes](release-source/SHA256SUMS)

## Explicitly not claimed

This evidence covers the tested native PTY widths, mouse and keyboard paths, and loopback Goal lifecycle. Physical Terminal font rendering, installed release archives, unrelated TUI surfaces, and other platforms require separate evidence.
