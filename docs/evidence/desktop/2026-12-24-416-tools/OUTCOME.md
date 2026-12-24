# Session MCP suggestions (#416)

macOS arm64. Before the change the fake ACP scenario failed to surface a tool
announcement arriving before the normal command list. The adapter now merges
session tools into live command events only, outside cached agent options.
Only the first 512 valid MCP entries are considered, with 24 shown per search.
Selection inserts editable text.

Checks in each client checkout:

- `cargo test --locked -p aster-agent-acp --test fake_acp` passed the executable
  suite including early announcement, deduplication and invalid names.
- `cargo test --locked -p aster-agent-acp --lib` passed 28/28.
- `cargo clippy --locked -p aster-agent-acp --all-targets --no-deps` and
  `cargo fmt -p aster-agent-acp -- --check` passed.
- `pnpm --dir apps/web test` passed 244/244. `pnpm --dir apps/web build`
  passed with chunk size warnings.

Root checks:

- `python3 -B docs/evidence/desktop/2026-12-24-416-tools/probe.py target/debug/aster-acp`
  passed with the repository stdio server and disposable ACL. One earlier
  run logged a bootstrap timeout before announcing the tool. The repeat
  checked an empty unavailable list and passed.
- Serve apps/web in each client via `pnpm exec vite --mode mock --host 127.0.0.1 --port 55171 --strictPort`
  (55172 for the second). `python3 -B docs/evidence/desktop/2026-12-24-416-tools/check.py 55171 55172`
  passed both Chromium cases with a synthetic thread tool, filtered lookup
  and exact draft assertion at 660 pixels.
- `just desktop-shared-check` verified 74 files and both identities.
  `python3 -B tests/desktop_shared.py` passed 4/4.

## Explicitly not claimed

No live third-party service, native window, pre-session tool enumeration,
implicit configuration import or model execution. The protocol and renderer
were tested separately.
