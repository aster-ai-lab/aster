# Desktop fork history fallback for #412

The Desktop RPC `threads.fork` calls `Core::fork_thread` in
`apps/desktop/crates/aster-core/src/sessions.rs`. When the native child has
no readable transcript, the UI falls back to the source timeline. A Claude
checkpoint can identify a user message while the completed turn carries the
assistant UUID. The old copy loop never found that checkpoint and copied
later messages into the child view.

The native fork still runs with the original checkpoint. Nonempty native
history still wins. With no native items, a whole fork retains the full
timeline. An explicit cut includes items through exactly one matching turn
end. A blank, missing or ambiguous cut leaves the child timeline empty.
This only affects the Desktop view. No parent messages are sent as prompts.

## Verification

Tested on macOS 27.2 arm64 with stable Rust 1.99.1, using an archive of
Desktop `91d932b` and its existing Cargo target cache.

- Before the fix, `cargo test --locked -p aster-core --all-features --test websocket`
  failed at the new Claude fork assertion. The child had five source items,
  including the later “Hold active turn” message and its cancellation.
- `cargo fmt --all -- --check` passed on the standalone fix and the combined
  snapshot with #409.
- `cargo test --locked -p aster-core -p aster-agent-acp --all-features --lib`
  passed on the combined snapshot with 217 core tests, 23 ACP tests and three
  ignored. The new unit test covers whole, first, last, missing, duplicated
  and empty cuts.
- After the fix three runs of the WebSocket binary timed out at
  `tests/websocket.rs:1393` waiting five seconds for the fake history file
  event, before reaching Claude. The fixture ran separately with
  `cargo test --locked -p aster-core --all-features --test claude_only`.
  This temporary target in the archive invoked the original
  `tests/fixtures/claude.rs` exercise under its existing 30-second timeout.
  It passed, including the empty initial view and subsequent native history
  after reindexing. The temporary runner emitted unused-code warnings for
  omitted scenarios and was removed.
- Once filesystem activity subsided, running the same unmodified
  `websocket-5e174fa61ff74d02` executable from the archived
  `crates/aster-core` directory exited 0. The full run passed the file
  notification check and the Claude and Codex fixtures. No timeout or
  assertion changed.
- Combined `cargo clippy --locked -p aster-core --all-features --all-targets --no-deps`
  exited successfully. The sole warning was the unrelated existing
  `permissions_set_readonly_false` in `workspace/office_tests.rs:118`.
- `git apply --check` and `git apply --check --cached` accepted the standalone
  patch on Desktop `8b8aee8`.

## Native Aster integration still needed

Parent Core passed 14/14 with the aster-core lib test executable and
`--test-threads=1 agent_api::transcript::tests`. The terminal client in
`crates/terminal/crates/codegen/aster-pager/src/acp/prefix_fork.rs`
uses the native transcript page and prefix fork endpoints. Desktop needs
to associate each completed reply with its canonical boundary entry, pass
the expected cut and workspace with a new session ID, and persist parent,
child and boundary IDs for navigation after restart. Local timeline IDs
are insufficient. Verify two independent children of the same reply,
unchanged source history, rename and archive before enabling the UI.

## Explicitly not claimed

The cause of the three earlier file-watcher timeouts remains unconfirmed. No full workspace, live agent,
headed Desktop, Windows or Linux results are claimed. This fix does not
enable Aster ACP turn-level forking, persist branch ancestry or implement
the requested branch navigation and management UI. Issue #412 remains open.
