# Desktop #409 — Refresh existing Aster sessions before model selection

At Desktop `e434e04` an explicit fresh catalog read still left an attached
thread offering a retired model and missing Flash. Its own SQLite snapshot
took precedence over the newer workspace cache. Provider reload could also
remove the model picker entirely from an idle thread.

Desktop `8b8aee8` requests the native workspace catalog when an existing
Aster thread opens the model picker. The UI withholds historical choices
while waiting. This read uses the same ACP initialization data as new
threads. It updates model choices in matching loaded sessions and existing
SQLite records without rewriting the selected value or dependent settings.
Unopened threads refresh on demand. A model change on a retired connection
uses the existing resume path with the original session ID. A running turn
returns Busy before replacement.

## Desktop checks

Tests used macOS arm64, stable rustc 1.99.1, Node 24.21.0, the existing
Desktop target directory and `RUST_MIN_STACK=16777216`. Isolated sources
came from `git archive` with just the issue patches applied.

- `cargo test --locked -p aster-core --all-features --lib old_threads_refresh`
  failed 1/1 before the change. Afterward 1/1 passed, including the live
  and idle cases, the reopened cache, another workspace, preservation of
  the selected model and history, a busy turn and the next adapter send.
- `cargo fmt --all -- --check` passed. The command
  `cargo test --locked -p aster-core -p aster-agent-acp --all-features --lib`
  passed 239 with 3 ignored on the isolated fix before the final busy
  assertion. On `91d932b` with both #409 and #412 applied, the same checks
  passed with 217 Core and 23 ACP tests including the busy assertion. The
  private corpus and local voice benchmarks stayed ignored (3).
- `cargo clippy --locked -p aster-core --all-features --all-targets --no-deps`
  completed with the existing `permissions_set_readonly_false` warning in
  `workspace/office_tests.rs:118`. The fixture should restore its original
  permissions on Unix in a separate change.
- In `apps/web` on `91d932b` plus #409, `node_modules/.bin/tsc --noEmit`,
  `node_modules/.bin/vitest run` (184/184 in 29 files) and
  `node_modules/.bin/vite build` passed. The snapshot linked the installed
  dependencies and Office output. pnpm rejected a linked dependency
  directory, so these commands used its installed executables directly.
  Vite reported large chunks and browser externalization of crypto.

## WebKit picker

I used a separate copy of the `8b8aee8` renderer with only the mock
`019a7f3e-raw-log` fixture in `src/mock/fixtures.ts` adjusted. Its thread ID
prefix and agent ID became `aster`, its model became `one/atlas`, and its
commands and options came from `agentOptions.aster`. The cloned model
option kept only `choices.slice(0, 1)`. The mock catalog retained all three
choices. No production renderer file changed for the probe.

From the copied Desktop `apps/web` I built and served that fixture using
the commands below. The [WebKit harness](../2026-12-23-408/webkit.swift)
was compiled for #408 on this same checkout. Set `E` to this directory
and `WK` to that executable. Run the final command in a separate shell
once the loopback preview reports ready.

```sh
node_modules/.bin/vite build --mode mock
node_modules/.bin/vite preview --mode mock --host 127.0.0.1 --port 53409 --strictPort
"$WK" 'http://127.0.0.1:53409/t/aster%3A019a7f3e-raw-log?lang=en' "$E/picker.js" final
```

The initial launch preceded preview readiness. Early probes also attempted
to click before layout settled. The [final probe](picker.js) waited for an
enabled trigger and used a pointer event sequence. It returned all three
choices, `one/atlas`, `two/atlas` and `two/nova`, with the first still
selected. Choosing Nova updated the trigger. No prompt was sent.

## Local ACP relay

From the parent checkout run
`python3 docs/evidence/desktop/2026-12-23-409/relay.py target/debug/aster-acp`.
The test used a private copy of the local 9.5.1 binary, an isolated home,
a temporary ACL and a loopback SSE endpoint. [The probe](relay.py) started
two sessions, kept the first process alive and loaded both IDs in another
process using `_meta.aster/sessionModelId`. Both reported `mock/flash`.
Two `session/set_model` calls also succeeded. The model with an unset
credential was absent from both initialize results and both loaded catalogs.

The endpoint received exactly two requests, first `previous` with 2
messages, then `flash` with 4. The second request included the first user
message and assistant response. Catalog and selection operations generated
no inference requests. The second process logged a memory-store lock and
skipped optional memory recall while the original process was alive.

## Explicitly not claimed

The renderer, Desktop service and real ACP checks exercised separate
boundaries. No production account, hosted inference, installed Desktop
bundle or real user history was used. No Windows, Linux, full Tauri
workspace or native cross-platform CI result is claimed.
