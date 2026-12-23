# Manual recovery from model failures

The reported gateway responded with HTTP 402 and `insufficient_quota` on
a minimal direct chat request. No credentials or original conversation data
are used in this regression suite.

## Reproduction and recovery

Before the fix, a local 402 response caused a raw JSON-RPC error in chat and
the next queued message went to the same rejected model. HTTP 429 carrying
the explicit quota code made 11 attempts and exposed a synthetic private
error body. A separate test with a missing agent at queue resume showed
that a synchronous send failure also discarded queued messages.

Desktop uses the existing paused queue for the built-in ACP adapter. A single
unanswered input goes back to the front when space is available. Empty
stream placeholders are ignored. A partial answer, tool activity, multiple
inputs or a full queue leaves the original visible in history without adding
a retry. Follow-ups remain paused. A model change alone sends no prompt.
The user reviews the queue and resumes it manually.

## Local checks

Apple Silicon macOS, pinned parent Rust toolchain, stable client toolchain.
From the parent checkout, `cargo build --locked -p aster-acp --bin aster-acp`
built the companion. Each client was built from its own checkout using
`pnpm --dir apps/web build` followed by
`cargo build --locked -p aster-cli --all-features --bin aster-client`.
The [browser driver](../2026-12-23-e2e-models/browser.py) launched each
`aster-client serve --port 0` with an isolated home and the local ACP.
Headless Chromium exercised the production renderer and WebSocket service.

```sh
export PLAYWRIGHT_BROWSERS_PATH="$PWD/target/k-dev/pw-browsers"
driver=docs/evidence/desktop/2026-12-23-e2e-models/browser.py
for app in desktop work; do
  run_case() { target/k-dev/web-driver/bin/python "$driver" --app "$app" "$@"; }
  run_case --single-retry
  for status in 400 401 402 403 404 413 422 429 503; do run_case --reject "$status"; done
  for status in 429 503; do run_case --transient "$status"; done
  run_case --queue control
  run_case --queue revoke
  run_case
done
```

All 30 cases passed across both clients. The Chinese single-input case
kept an independent draft intact. Each rejection case reloaded the page,
changed models, verified no prompt was sent by selection, then resumed and
checked both requests in order. A hard quota response made one attempt.
A persistent 503 exhausted the configured 11 attempts. Temporary rate
limits and 503s recovered on the original model after one retry. The relay
checked product identity in every captured streaming conversation.
A separate run per client also revoked imported accounts between a 402
and switching models. Both passed.

- `pnpm --dir apps/web check:i18n` passed for 1,477 keys across eight languages
  per product. `pnpm --dir apps/web test` passed 215 tests per product.
- In each client, `cargo fmt --all -- --check` and
  `cargo clippy --locked -p aster-core -p aster-agent-api --all-features --all-targets --no-deps -- -D warnings`
  passed. `cargo test --locked --workspace` with isolated TS_RS_EXPORT_DIR
  passed 538 tests for Desktop and 548 for ToWork, 15 ignored per workspace.
  Desktop initially timed out waiting for the external child tool event in
  websocket.rs. The full suite passed on rerun without timeout changes.
- `just desktop-shared-check` verified 52 shared files and both identities.
  `python3 -B tests/desktop_shared.py` passed four tests.
- Parent `cargo fmt --all -- --check` passed.
  `cargo test --locked -p aster-acp --test unattended_resilience_e2e --test transport_resilience_e2e`
  passed 10 tests including TCP reset, header timeout, goal recovery,
  permanent denial and malformed tool call recovery.
- `cargo test --locked -p aster-core --lib llm::error::provider_failure_tests`
  passed four cases including negative controls for free text and ordinary limits.
  `cargo clippy --locked -p aster-acp -p aster-core --all-targets --no-deps`,
  `cargo check --locked --workspace --all-targets` and
  `cargo check --locked -p aster-core --features ci-all,deep-live` passed
  with warnings. The two Clippy findings in turn.rs concern existing argument
  counts on stream_turn and drain_turn. Their signatures are unchanged.
  Review those signatures separately when changing the turn interface.
  Checks also reported future-incompatible dependencies.

## Explicitly not claimed

A client cannot add funds, unblock a provider account, or guarantee external
availability. No other live model received the conversation. These checks
exercise recovery with a local gateway and do not verify a replenished
account. Queue retention covers a page reload in the same running service,
not a full application restart. The checks do not cover native Windows or
Linux UI, every provider protocol, or a new installed release.
