# Session branches through the Desktop service (#412)

An explicit native fork now stores the source thread ID and its checkpoint
in the child overlay. Whole forks record the last available turn end.
The thread list can page direct forks independently from subagent links.
These links survive index rebuilds. Forgetting a source removes the link
from each surviving child without deleting those children. The initial
WebSocket regression against the old implementation found a missing
`forkParentId` on the new child. The updated test checks the fork reply,
open, indexed listing, direct parent filter and a fresh index after restart.

## Verification

On macOS 27.2 arm64, the [service probe](client.mjs) ran against a scoped
Desktop archive built with stable Rust 1.99.1 and a local companion built
with Rust 1.97.1. Use Node 26.13.1 with WebSocket Origin header support.
From the parent checkout, with the Desktop submodule initialized, run

```sh
cargo build --locked -p aster-acp --bin aster-acp
(cd apps/desktop && cargo build --locked -p aster-cli --all-features --bin aster-client)
node docs/evidence/desktop/2026-12-23-412-client/client.mjs apps/desktop/target/debug/aster-client target/debug/aster-acp
```

The probe passed 1/1. It logged into a temporary local service, checked
the advertised fork capability and started a two-turn Aster session.
Between turns, a settings update denied account imports. The mock Cursor
model disappeared from the catalog and remained absent after restart.
Two branches from the first reply received only that prefix at the local
model relay. Neither received the second turn or the other branch's answer.
Both were renamed and one archived. After restarting the service, both
titles, distinct archive states, the source relationship and the original
turn ID were present. The original retained both turns.

See [native replay](../2026-12-23-412-native/OUTCOME.md) for the exact
model inputs and [WebKit replay](../2026-12-23-412-web/OUTCOME.md) for
navigation, sidebar and archive behavior.

## Combined Desktop checks

Desktop `e1a491c` has the same 40 changed files byte for byte as the
combined verification snapshot. These commands ran at its root.

- `cargo fmt --all -- --check` passed.
- `cargo test --locked -p aster-core -p aster-agent-acp -p aster-proto --all-features --lib`
  passed 218 Core, 23 adapter and 195 protocol tests, with three Core tests
  ignored. The protocol suite regenerated the TypeScript bindings.
- `cargo test --locked -p aster-agent-acp --test fake_acp` and
  `cargo test --locked -p aster-core --all-features --test websocket`
  each passed, including Claude and Codex regression scenarios.
- `cargo clippy --locked -p aster-core -p aster-agent-acp -p aster-proto --all-features --all-targets --no-deps`
  passed with the existing permissions warning at
  `workspace/office_tests.rs:118`. Restore the original permissions in that
  fixture separately. No warning pointed to the changed lines.

## Explicitly not claimed

The WebKit UI and native client checks ran separately. No released
application bundle, real customer account, hosted inference, or Windows
native runtime was used. The parent build includes pre-existing local
edits. Only the scoped ACP and Desktop changes are included in this delivery.
Old companions without the negotiated capability do not provide native
per-turn forks. Inherited messages have no new child-owned completion ID.
