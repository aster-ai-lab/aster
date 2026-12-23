# Independent Aster Desktop and ToWork clients

On macOS 27.2 arm64 with Cargo 1.99.1, Node 26.13.1 and Chromium 161.0.8219.4.
Both clients used local debug builds, synthetic accounts and loopback relays.

## Sharing and product identity

[Maintenance instructions](../../../desktop-shared.md) describe the two standalone builds.
Session dispatch and native branching use common implementations. UI labels come
from each product's translations. The adapter removes the exact default ACP
provider description and keeps custom descriptions.

- `just desktop-shared-check` and `just desktop-shared-sync` checked 50 files, zero updates.
- `python3 -B tests/desktop_shared.py` passed 4 tests.
- In ToWork, `cargo test --offline -p aster-proto` passed 197 tests and refreshed four generated bindings.
- In each client's `apps/web`, `node_modules/.bin/tsc --noEmit`, `node_modules/.bin/vite build`
  and `node scripts/check-i18n.mjs` passed with 1,468 keys in eight locales per product.
  `node_modules/.bin/vitest run` passed 215 on Desktop. ToWork passed 214 with one
  5 s timeout in storeResync under concurrent builds. A full rerun with
  `node_modules/.bin/vitest run --maxWorkers=2` passed 215 with unchanged timeouts.
- In each submodule, `cargo fmt --all -- --check` and `cargo build --locked -p aster-cli` passed.

- In each submodule, `cargo clippy --locked --workspace --all-targets -- -D warnings`
  and `cargo clippy --locked -p aster-agent-acp -p aster-core -p aster-desktop -p aster-proto --all-targets --no-deps`
  passed. No warnings were reported.
- `cargo test --locked --workspace` with TS_RS_EXPORT_DIR set to a separate
  temporary directory per client passed. Rust test harness totals were
  Desktop 535 passed and 15 ignored, ToWork 545 passed and 15 ignored.
  Ignored tests include live agents and real account history.
- `git diff --check` passed in both clients and for the parent justfile.

## End-to-end checks

From the parent with the local ACP companion and freshly built clients, using
`target/k-dev/web-driver/bin/python` and `PLAYWRIGHT_BROWSERS_PATH=$PWD/target/k-dev/pw-browsers`.

- [browser.py](../2026-12-23-e2e-models/browser.py) with each of `--app desktop` and
  `--app work`, each run with no queue argument, `--queue control` and `--queue revoke`.
  All six passed. Checked identity on requests, model refresh, persisted choices,
  reconnect, branch history, nested and whole forks, queue retention and explicit resume.
- [run.py](../2026-12-23-cross-client-forms/run.py) passed five cases per client.
  Corrected form submission, cancellation, expiration, restart and offline recovery.
  Each recovery completed one write.
- `node apps/work/scripts/check-model-routing.mjs apps/work/target/debug/aster-client target/debug/aster-acp`
  passed. Repeating with `apps/work/apps/desktop/src-tauri/towork.acl` passed all four groups,
  including bundled discovery, saved connections, invalid ACL retention, model identity,
  four quick chats, 13 turns, four restarts and data relocation with rollback.

## Native macOS checks

Both clients passed idle, waiting and running cases. Checked Pinyin composition,
path entry, Settings backspace, tray restoration, Cmd-Q confirmation, cancellation,
backgrounding and explicit termination. The first Desktop run observed an AX tree
difference following Settings backspace. A complete rerun with extra diagnostic
output and the same equality assertion passed. The cause of that transient
difference remains unconfirmed.

From each submodule after the web build, ran
`cargo build --locked -p aster-desktop --features tauri/custom-protocol`.
For the test bundles, used the plist and Resources setup from each
`scripts/dev-macos.sh` up to the resources copy. Copied the newly built executable
and parent `target/debug/aster-acp` into Contents/MacOS. Signed each temporary
bundle with `codesign --force --sign -` and verified with `codesign --verify --deep`.
The embedded browsing engine was outside these scenarios.

From the parent, with D pointing to the temporary bundle directory, ran

```sh
E=docs/evidence/desktop/2026-12-23-e2e-local
swiftc "$E/ax.swift" -o "$D/ax"
for name in Aster ToWork; do
  target/k-dev/web-driver/bin/python -B "$E/native.py" "$D/$name.app/Contents/MacOS/$name" "$D/ax"
done
```

## Explicitly not claimed

No live provider reliability or quota tests, signed installers, release publication,
Windows or Linux native runtime checks. The source manifest covers only listed paths.
