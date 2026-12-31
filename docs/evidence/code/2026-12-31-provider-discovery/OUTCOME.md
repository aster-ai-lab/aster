# Provider plans, discovery and editable zero limits (#445, #438)

macOS arm64, K 0.9.3 and desktop 04813e9. Tested isolated source exports.
Only synthetic credentials and loopback services. Plan presets were checked
as field values. All HTTP calls in the fixture targeted a local server.

- In k ran `k lock --offline`, `k check apps/aster-desktop/main.k --offline`
  and `k build apps/aster-desktop/main.k --offline -o ../aster-desktop-host`.
  `python3 scripts/kact/tui_pair.py target/pairProbe` built
  aster-cli-pair-v1:2ef10a0dbd61a49a96635f17f026dfb1de5c5d7c:aarch64-apple-darwin.
- In apps/desktop ran `cargo fmt -p aster-proto --check`,
  `cargo test --locked -p aster-proto -j 2` (194 passed, generated bindings)
  and `cargo clippy --locked -p aster-proto --all-targets --no-deps -j 2`.
  In apps/web, `node scripts/check-i18n.mjs` passed 1478 keys in eight locales,
  `node_modules/.bin/vitest run` passed 257/257 tests and
  `node_modules/.bin/tsc --noEmit && node_modules/.bin/vite build` passed.
  `just desktop-shared-check` verified 95 sources and both product identities.
- With PYTHONPATH=scripts/kact, ASTER_K_DESKTOP_HOST pointing to the new host
  and ASTER_K_PAIR at target/pairProbe/bin (absolute paths), ran
  `python3 -m unittest -v test_desktop_providers.Connections test_k_desktop_history test_k_session_commands test_k_mcp_recovery`.
  Passed 21/21 in 37.549 s. Covered deduplication, 401, 403, 404, 429,
  redirect refusal, invalid input, saved keys and session start.
- `uv run --no-project --python 3.13 --with playwright==1.66.1 python docs/evidence/code/2026-12-31-provider-discovery/provider_flow.py`
  passed on the production renderer in Chrome. Verified the host process path
  with ps. Switched plans, checked key clearing, automatic discovery and
  refresh, simulated an invalid key, selected a model, saved and reloaded.
  A previous run failed because the model editor required a minimum of one.
  The final run rejected a negative limit, saved two zeros, restored the
  model, removed it and saved a manual model after a 403. The browser used
  a local bridge fixture. Native vault checks are in the provider-vault outcome.
- From the isolated snapshot, `python3 scripts/kact/formal.py --output target/issues-formal-probe445`
  verified and replayed 306 SMT obligations and explored 257336 states across
  14 bounded TLA+ models. K source identity matched
  770aec9a7cafa1452e8cbb3fab9aca0f356db49535cebdfe27d29d0f4c29f1eb.

## Explicitly not claimed

No native GUI or other OS run, live vendor inference, per-model entitlement guarantee, or missing-default startup repair. Listing models cannot prove inference authorization.
