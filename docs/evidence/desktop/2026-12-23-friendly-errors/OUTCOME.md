# Friendly error messages

Test host was macOS 27.2 arm64 with Rust 1.99.1, Node 26.13.1 and pnpm 12.18.0. Both client repositories were tested independently. All provider requests in the browser scenarios use a local fixture and disposable configuration.

## Behavior

A failed prompt with no reason produces an error notice. Internal JSON-RPC objects are not serialized into prompt notices. Known provider errors retain their translated advice. An unknown turn asks the user to check for changes before retrying or switching models. Plain diagnostic text is available on demand. Missing or opaque notification content gets a localized fallback. The retry decision remains with the user.

## Verification

Run in each client directory.

- `pnpm --dir apps/web check:i18n` checked 1,482 keys in eight locales per app.
- `pnpm --dir apps/web typecheck`, `pnpm --dir apps/web build` and `pnpm --dir apps/web test` passed with 219 tests per app. The initial toast fixture needed a preference store stub for the non-browser test environment. The production translator is used.
- `cargo fmt --all -- --check` passed in both clients.

At the parent root, `just desktop-shared-check` checked 53 shared files and both identities. `python3 -B tests/desktop_shared.py` passed four tests.

With `TS_RS_EXPORT_DIR=/tmp/aster-friendly/ts-$app` set per client, `cargo test --locked --workspace` reported 539 passed in desktop and 549 in work, with 15 ignored per client. The first desktop run failed at transport.rs:392. The isolated `cargo test --locked -p aster-agent-api --test transport` and full rerun passed. The first work run timed out waiting for a history event at websocket.rs:1679. Its full rerun passed unchanged. Neither initial failure is claimed fixed. Both clients passed `cargo clippy --locked -p aster-agent-acp -p aster-agent-api --all-features --all-targets --no-deps -- -D warnings`.

After the renderer build, each client was built with `cargo build --locked -p aster-cli --all-features --bin aster-client`. The driver launched each freshly built client with `serve --port 0`, using the local ACP companion built with `cargo build --locked -p aster-acp --bin aster-acp`. Chromium 161.0.8219.4 passed eight scenarios in total.

```sh
export PLAYWRIGHT_BROWSERS_PATH="$PWD/target/k-dev/pw-browsers"
driver=docs/evidence/desktop/2026-12-23-e2e-models/browser.py
for app in desktop work; do
  target/k-dev/web-driver/bin/python "$driver" --app "$app" --single-retry
  for notice in empty protocol diagnostic; do
    target/k-dev/web-driver/bin/python "$driver" --app "$app" --notice "$notice"
  done
done
```

Each scenario verifies manual model selection, explicit resume, preserved draft and tenant identity. The baseline uses a local HTTP 402 response. The other three substitute only the notice text at the WebSocket boundary to exercise legacy errors, including diagnostic disclosure.

## Explicitly not claimed

No live commercial provider, live balance, new installer, native window, Windows or Linux runtime was tested here. The renderer substitutions do not prove those errors originate from a particular provider. No automatic failover or guarantee of upstream availability is implied.
