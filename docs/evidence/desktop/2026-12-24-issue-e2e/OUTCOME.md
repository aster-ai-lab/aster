# Desktop issue regression run, 2026-12-24

macOS arm64, Rust 1.97.1 (parent), stable (clients), Node 26.13.1, Codex CLI
0.180.0. Local working tree with pre-existing changes. Both web renderers
and services were rebuilt. All user profiles and providers were disposable.

## Build and verification

From the repository root:

```sh
cargo build --locked -p aster-acp --bin aster-acp
cargo test --locked -p aster-acp --lib initialize_lists_only_enabled_mcp_names
cargo fmt --all -- --check
cargo clippy --locked -p aster-acp --all-targets --no-deps -j 2
cargo check --locked --workspace --all-targets -j 2
cargo check --locked -p aster-core --features ci-all,deep-live -j 2
just desktop-shared-check
python3 -B tests/desktop_shared.py
python3 -B tests/desktop_kylin_native.py
```

Passed (one focused ACP test, 74 shared files, two identities and 4/4 tests
in each Python suite). Existing warnings include unused code, compact unwind
size and future incompatibility in block and proc-macro-error2.
No Clippy finding identified on changed lines.

In each client checkout:

```sh
pnpm --dir apps/web build
pnpm --dir apps/web test --maxWorkers=3
cargo build --locked -p aster-cli --all-features --bin aster-client
cargo test --locked -p aster-agent-acp --lib
cargo test --locked -p aster-agent-acp --test fake_acp
cargo test --locked -p aster-core --all-features --lib
cargo fmt -p aster-agent-acp -- --check
cargo fmt -p aster-core -- --check
cargo clippy --locked -p aster-agent-acp --all-targets --no-deps
cargo clippy --locked -p aster-core --all-features --all-targets --no-deps
```

Both builds passed with Vite warnings. Per client 244 web tests, 29 adapter
tests and the fake-agent executable passed. Client core passed 234 and 244
tests respectively, skipping three private history and voice cases each.

## Integrated scenarios

From the parent root with Playwright Chromium available and the checkout and
temporary directory on the same filesystem:

```sh
D=docs/evidence/desktop/2026-12-24-issue-e2e
for app in desktop work; do
  C="apps/$app/target/debug/aster-client"
  python3 -B "$D/mcp.py" "$app"
  node "$D/service.mjs" "$C" target/debug/aster-acp
  node "$D/service.mjs" "$C" target/debug/aster-acp "$(command -v codex)"
done
```

All six passed using the local service's authenticated interface.

- #416 initially failed to find the configured books option before the first
  message. Headless Chromium now selects a real local skill and an enabled
  connector while the disabled one is absent. No server start or model
  request occurs on selection. After submission the real stdio fixture
  advertises lookup. Selecting its draft and sending returns the tool
  output to the local model relay and renders the final answer.
- #410 originally lost the first turn boundary on mid-request revocation.
  With a held HTTP response the old turn now ends as cancelled. The queue
  remains paused, manual resume sends the second message once and the mock
  account remains absent after a service restart. The requests use a
  configured local model, never the synthetic imported account.
- #413 the native Codex app-server executed two echo commands, received
  English outputs and performed /compact with an English summary from a
  local Responses fixture. The next model input included that summary and
  the exact Chinese follow-up. The final Chinese reply reached thread history.

## Explicitly not claimed

No live GPT inference, third-party Zotero, pre-session tool enumeration,
automatic external configuration import, OS-level process isolation, native
WebView, Windows or Kylin execution, installer publication or website changes.
