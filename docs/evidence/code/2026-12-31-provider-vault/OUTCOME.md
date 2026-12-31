# Local provider credentials (#445)

macOS arm64, K 0.9.3, Rust 1.99.1, desktop 76dbb28. Separate temporary homes,
synthetic credentials and local HTTP fixtures only. The first host lacked the
providers RPC. The native bridge now binds credentials to provider, protocol
and endpoint. K passes temporary environment slots only to the built-in ACP,
which clears them after ACL resolution.

- Isolated source exports. From k, `k lock --offline`,
  `k check apps/aster-desktop/main.k --offline`,
  `k build apps/aster-desktop/main.k --offline -o ../aster-desktop-host`.
  Built `python3 scripts/kact/tui_pair.py target/pair445` with identity
  aster-cli-pair-v1:499ae44699cbb8d01eb6ebd856b4cf1d9b086da3:aarch64-apple-darwin.
- With PYTHONPATH=scripts/kact, ASTER_K_DESKTOP_HOST pointing at the host and
  ASTER_K_PAIR at target/pair445/bin (absolute paths), ran
  `python3 -m unittest -v test_desktop_providers.Connections test_k_desktop_history test_k_session_commands test_k_mcp_recovery`.
  Passed 20/20 including a restart with zero context and output, rotation,
  removal, unavailable vault and checking the tool environment.
- Desktop `cargo fmt --all -- --check` reported an existing line break in
  crates/aster-core/build.rs. `cargo fmt -p aster-desktop --check`,
  `cargo clippy --locked -p aster-desktop --all-targets --no-deps -j 2 --features tauri/custom-protocol`
  and `cargo build --locked -j 2 -p aster-desktop --features tauri/custom-protocol`
  passed using the production renderer from 63ec07d. No new Clippy warnings.
  `cargo test --locked -p aster-desktop --lib -j 2` passed 26, ignored 4.
  `cargo test --locked -p aster-desktop --lib -j 2 window::credentials -- --include-ignored`
  passed 4/4 including a real temporary Keychain entry, invalid token and binding
  rejection, restart, local authenticated inference, deletion and failed reuse.
  `just desktop-shared-check` verified 95 sources and both identities.
- From the isolated snapshot, `python3 scripts/kact/formal.py --output target/issues-formal-445`
  verified and replayed 306 SMT obligations and explored 257336 states across
  14 bounded TLA+ models. K source identity matched
  df0a80bc2cfbc57899eb18ed84032b850a0ff5d24a814cdb30517e289f499081.

## Explicitly not claimed

No live provider, external agent, Windows or Linux vault, OS sandbox or native GUI run. The package tests do not establish workspace-wide formatting compliance. Model discovery is a separate change.
