# Terminal task title and suggested draft

The fullscreen and inline views show the generated title in the existing location row. Minimal shows it beside the idle hint and sends the existing terminal notification escapes. Its composer footer shows `tab accept` while a suggestion is visible. The generated title is projected into the existing local startup summary before it appears in the Pager. The storage update keeps a manually pinned title.

## Baseline

- The local release-source CLI 0.4.11 pair received typed metadata through a proxy over its real ACP companion. At 96×28, fullscreen and inline emitted the running and settled OSC title but lacked a visible in-app title. Minimal showed the suggested text without either a title or its acceptance hint. Both focused title render tests failed. [Baseline PTY](baseline/replay.log) · [Fullscreen red](baseline/pager-title-red.log) · [Minimal red](baseline/minimal-title-red.log)
- The first follow-up pair passed the live title and suggestion checks. A new CLI process running `--resume "Verify queue recovery"` could not resolve the title from its local summary. [First pair PTY](first-pair/pty-96.log) · [Cold failure](first-pair/resume-by-title-before.txt)

## Verification

- The matched projection pair used macOS ARM64 and rustc 1.97.1. The native PTY used the real paired ACP process and a loopback model. Fullscreen, inline and Minimal each saw one title-generation request while the held turn ran and one suggestion request after it settled. They emitted OSC titles in both states. Fullscreen and inline showed the title in both states. Minimal kept activity during the turn and showed the title with `/help` once idle. [Pair build ID](projection/BUILD_ID) · [SHA-256](projection/SHA256SUMS)
- At 96×28, Tab inserted the suggestion. At 68×18, Right did the same. Continued typing edited the draft and the provider still recorded one ordinary turn. Escape dismissed the suggestion in a separate replay. Restarting fullscreen with `--resume "Verify queue recovery"` restored the title and previous response with no new model request. [96×28](projection/projection-96.log) · [68×18](projection/projection-68.log) · [Cold resume](projection/projection-cold.log) · [Restored frame](projection/fullscreen-cold-restored.txt)
- An actual macOS Terminal window used FiraCode-Regular. Terminal reported 96×28 for the running and settled wide frames and 68×18 after resizing. [Font and tty receipt](projection/projection-fira.log) · [Running title](projection/fira/running-title.png) · [Settled wide](projection/fira/settled-wide.png) · [Settled narrow](projection/fira/settled-narrow.png)
- The two title-render regressions passed after the first Pager change. That build also passed 14 header tests, 46 suggestion tests, and all 103 Minimal library tests. [Title regressions](first-pair/new-title-render-tests.log) · [Library receipts](first-pair/libraries.log)
- With the projection in place, the `title` filter passed 201 Pager and three Minimal tests. This included the notification projection and manual-pin test and the existing pre-sandbox title selection tests. Workspace formatting and supported-feature Clippy passed. Clippy retained existing warnings. [Title tests](projection/title-test-summary.log) · [Clippy](projection/clippy-summary.log)
- The local CLI 0.5.0 and ACP 9.4.0 pair passed the same six native viewport cases and the fullscreen cold resume. The Cargo build began before the release-source commit and its CLI version string displays `1408a488e2d6`. Both executables report the same pair build ID. [Identity](local-0.5.0/pair-identity.log) · [96×28](local-0.5.0/050-normal.log) · [68×18](local-0.5.0/050-narrow.log) · [Cold resume](local-0.5.0/050-cold.log)

The replay drivers are [replay_pager.py](../replay_pager.py) for native PTY and [terminal_pager.py](../terminal_pager.py) for macOS Terminal. Run them with the paired binary directory and scratch space on the external drive. The PTY driver accepts the vt100 decoder built from the existing [terminal cell exporter](../../2026-12-03-tui-goal-insets/vt_cells.rs).

## Explicitly not claimed

Terminal verification covers the recorded macOS viewports and controlled provider responses. Name-based cold startup was exercised in fullscreen using a generated title on a writable local workspace.
