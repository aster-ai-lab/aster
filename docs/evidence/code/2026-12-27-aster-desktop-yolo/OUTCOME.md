# Aster Desktop YOLO permissions

Tested the standalone Desktop 0.8.3 checkout at `apps/desktop` on macOS 27.2.1 arm64 with Rust 1.100.1, pnpm 10.28.2 and the locked dependencies. The parent is `7cf2f5fe1` and the Desktop base is `179eeb65f62a3b7fc4f192177295967734556826`.

## Reproduction and behavior

The existing ACP adapter accepted Aster's native mode but still published ordinary permission requests as pending interactions. The original automatic responder was specific to Antigravity. In the new stdio regression, an Aster peer advertises default mode, confirms `session/set_mode` and asks for execution while the first YOLO prompt is running. Before the fix the test exited 101 with `YOLO published a tool approval`.

An Aster turn now records the confirmed mode at submission. Automatic replies require that turn to be active and the current mode to still be YOLO. Interruption revokes automatic approval for that turn. History replay and unsolicited activity do not acquire permission. The adapter uses the peer's single-use option ID. It cancels a request without that option instead of granting permanent access. Actual questions still reach the user. The implementation does not depend on the executable, the shell name or a command string.

## Verification

Run in `apps/desktop` from the parent checkout.

```sh
cargo test --locked -p aster-agent-acp --test fake_acp
cargo fmt --all -- --check
cargo test --locked -p aster-agent-acp --lib --test fake_acp
cargo clippy --locked -p aster-agent-acp --all-targets --no-deps
cargo clippy --locked --workspace --all-targets --all-features -- -D warnings
cargo test --locked --workspace --all-features
cargo test --locked -p aster-agent-api --all-features --test transport
cargo test --locked --workspace --all-features --no-fail-fast
pnpm --dir apps/web install --frozen-lockfile
pnpm --dir apps/web build
pnpm --dir apps/web test src/state/taskMode.test.ts src/api/agentOptions.test.ts src/lib/approvals.test.ts src/lib/agentLabels.test.ts
pnpm --dir apps/web check:i18n
pnpm --dir apps/web test
git diff --check
```

- Formatting, focused Clippy and workspace Clippy with warnings denied passed. All 29 adapter unit tests and the standalone fake ACP suite passed after the fix.
- The first workspace run stopped at the existing process tree shutdown assertion in `crates/aster-agent-api/tests/transport.rs:392`. All 6 transport checks passed in isolation. A full rerun with unchanged sources and timeouts exited 0. The Rust test summaries counted 542 passed, 0 failed and 15 ignored. The custom fixture binaries, including the ACP suite, passed separately.
- The peer received 3 single-use approvals for 2 Bash calls and 1 edit even with permanent access listed first. It received 1 cancellation for a permanent-only request. The client emitted 0 approval items and 0 waiting statuses for these 4 requests. The same session handled 1 free-text question and 1 default-mode permission timeout after switching back.
- The production web build passed. All 40 tests in the 4 selected web test files passed. The full suite passed 253/253 tests in 44 files. The localization check passed for 1,501 keys across 8 languages.
- An independent local playback using the parent repository's `session_contracts.Peer` and `tool_contracts.Playback` exercised `session/set_mode`, then `session/prompt` with the Desktop timeout metadata and no per-prompt permission override. Each of the local K and Rust companions completed 4 synthetic YOLO Bash operations with 0 approval requests. The 4 default-mode calls per companion asked each time. The model endpoint was loopback-only. This isolates a peer that still asks despite YOLO from the ordinary local backend path.

## Explicitly not claimed

No Windows or Linux runtime was tested. No live GUI, installed Windows companion, production account, release artifact or OS-level consent prompt was exercised. The regression covers the Aster ACP client when a peer asks during a YOLO turn. It does not establish why a particular installed peer sent the request. No commit, push or parent gitlink update was made.
