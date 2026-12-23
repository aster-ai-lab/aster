# Kylin V10 SP1 x86_64 browser client candidate (#411)

## Scope

The reported native Desktop build requests GLib 2.70+ on a system
providing 2.64.6 and lacking WebKitGTK 4.1 and libsoup 3. The existing
Studio Flatpak builds a different executable and product. Keep Tauri
dependencies and the official release channels unchanged.

Build the standalone Desktop workspace's own `aster-client` with the same
agent features as its Tauri host. This can serve the embedded UI locally
through an existing browser. The standalone static CLI CI job checks only
health. Its `aster-core/build.rs` accepts an absent `apps/web/dist` and
the HTTP handler then serves a placeholder. The candidate build runs the
parent Office checks and requires byte-identical HTTP responses for the
index and JavaScript entry, plus local authentication.

## Verification

macOS arm64 build host, Desktop stable Rust 1.99.1, Zig 0.17.1,
cargo-zigbuild 0.24.1, Node.js 26.13.1. The target is
`x86_64-unknown-linux-musl` with `claude,codex,acp,antigravity-store`.
Tests use Docker Linux with x86_64 emulation and networking disabled.

- In an isolated snapshot of Desktop `9bcf08b` with the parent's Office
  output and installed web dependencies, `node_modules/.bin/tsc --noEmit`
  and `node_modules/.bin/vite build` in `apps/web` passed 2/2. Vite
  reported the existing browser crypto externalization and chunk-size warnings.
- `cargo tree --locked -p aster-cli --features claude,codex,acp,antigravity-store --target x86_64-unknown-linux-musl --prefix none`
  found no GTK, GLib, WebKitGTK, JavaScriptCoreGTK, libsoup, Wry or Tauri crates.
- `cargo zigbuild --locked --release --target x86_64-unknown-linux-musl -p aster-cli --features claude,codex,acp,antigravity-store -j 4`
  built the baseline client. `python3 scripts/check_desktop_office.py "$binary"`
  in a temporary matching parent layout verified 20/20 resources, including
  the exact kernel bytes.
- In a Debian Bookworm Python 3.12 container on arm64 with Linux x86_64
  emulation, `python3 tests/desktop_kylin_client.py "$binary" "$dist"`
  passed 1/1 with the production assets and rejected 1/1 stale JavaScript
  entry files. The check requires a static x86_64 ELF with RELRO, no interpreter
  or dynamic table, a non-executable stack and no UBSan runtime markers.
  It exercises HTTP over loopback, rejects an anonymous session, exchanges
  the local login token and confirms an authenticated local session.
- A disposable Python ACP fixture was registered as a custom agent in an
  isolated home. `aster-client probe fixture411 --cwd "$project" --prompt first`
  and `aster-client probe fixture411 --cwd "$project" --resume fixture411 --prompt second`
  passed 2/2. The fixture required a project path containing a space and
  Chinese characters, the same session ID, new → prompt → load → prompt
  lifecycle and a different expected reply marker for each turn.
- `bash -n scripts/build-desktop-kylin-client.sh` passed and the builder
  rejected a macOS host before running install steps. `git diff --check`
  passed for the edited README and whitespace checks passed for new files.
- The final snapshot matched all 761 regular files from
  `git -C apps/desktop archive e1a491ce64e2c3f4c825781bf244a5ff2ab96bf1`.
  Repeated both web commands, the dependency inspection and the release
  build with `--bin aster-client`. The final binary passed the same 20/20
  Office, 1/1 production UI and auth, 1/1 stale-entry rejection, and 2/2
  ACP fixture checks. `llvm-readelf --version-info` found no GLIBC references.
  The local candidate was 51,431,384 bytes. `shasum -a 256 -c aster-client.sha256`
  verified SHA-256 `de1a3c02ce2838e1965906d3973d16db7f3a6ee948fce842d8407cf190c66362`.

## Browser and session recovery

The same local candidate passed the browser test in headless Chromium
161.0.8219.4. The Linux service ran under Docker with `--network none` and a
temporary directory mounted for the fixture. A local test wrapper launched
the service and relayed loopback traffic through `docker exec -i` for
Playwright on macOS. The browser used the embedded production assets and
real Desktop HTTP and WebSocket handlers. Only the ACP agent was simulated.

- Ran `PLAYWRIGHT_BROWSERS_PATH="$PWD/target/k-dev/pw-browsers" target/k-dev/web-driver/bin/python -B tests/desktop_kylin_browser.py "$wrapper"`.
  On native Linux the script accepts the client executable directly.
- Confirmed the exact project directory with a space and Chinese characters.
  Both Chinese compositions reached the agent intact (2/2). Both replies
  rendered in the conversation. After the first turn, stopped the service,
  launched a new process and opened the same route in a fresh browser
  context. ACP `session/load` ran after restart. The second prompt continued
  the same thread, and both page reloads preserved the expected replies (2/2).
- Rechecked `shasum -a 256 -c aster-client.sha256` after the run. No local
  URL or session token was retained in the evidence.

## Manual candidate workflow

Added a dispatch-only Ubuntu 24.04 job using pinned Studio and Desktop
gitlinks. It runs the Linux build and browser check before archiving the
client, checksum and guide. The workflow has read-only repository access.
Ruby YAML parsing and `bash -n` passed for all three shell blocks.
The repository lists STUDIO_READ_TOKEN but no DESKTOP_READ_TOKEN. The
private Desktop checkout needs that read-only secret before dispatch.

Packaged the local e1a491c binary with `COPYFILE_DISABLE=1 tar -czf`.
Reopened the archive with `tar -xzf` into an empty directory. All three
filenames matched, `test -x aster-client`, `shasum -a 256 -c aster-client.sha256`
and `cmp` against the guide passed. Later account UI changes are outside
this snapshot.

## Explicitly not claimed

No Kylin V10 SP1 2503 hardware, kernel 5.4 runtime, native Tauri window,
system input method, default browser launcher, live model or production
agent was tested. The host was macOS, so the native Linux builder script
was not run end to end.
The verified build reused the existing parent Office generation and web
dependencies. The candidate is local only. No release or upload was made.
