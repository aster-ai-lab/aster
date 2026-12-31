# Report invalid model limits in Desktop (#438, partial)

macOS arm64, isolated K 0.9.3 source export and desktop 63ec07d.
The prior host returned success and partial options after a negative limit.
The new agents.options RPC reports invalid_config with the model, field
and file. Saved history can still load without catalog options. The client
does not suggest changing the startup model for this configuration error.

- `k lock --offline`, `k check apps/aster-desktop/main.k --offline` and
  `k build apps/aster-desktop/main.k --offline -o ../aster-desktop-host` in k.
  After including the missing pager logo in the source export, ran
  `python3 scripts/kact/tui_pair.py target/pair438b` successfully.
- With PYTHONPATH=scripts/kact and ASTER_K_DESKTOP_HOST and ASTER_K_PAIR set
  to the isolated host and target/pair438b/bin, ran
  `python3 -m unittest -v test_k_desktop_history test_k_mcp_recovery test_k_session_commands`.
  Passed 14/14. Checked negative context and output separately, zero context,
  model identity, no secret in error, unchanged file and a successful reload.
  Extra checkout fixture `python3 -m unittest -v test_k_cli_mcp_wire` passed 10/10.
- `just desktop-shared-check` verified 95 sources and both product identities.
  Under apps/web, `node scripts/check-i18n.mjs` passed 1470 keys in eight locales,
  `node_modules/.bin/vitest run` passed 256/256 tests and
  `node_modules/.bin/tsc --noEmit && node_modules/.bin/vite build` passed.
- `uv run --no-project --python 3.13 --with playwright==1.66.1 python target/issue-catalog-438/diagnostic.py`
  used Chrome, the production renderer, the new K host verified by ps and
  the earlier pair449/bin. The settings-only flow required no inference.
  Both Models and Agents displayed the same diagnostic without a secret.
  Models offered no startup repair. Correcting the limit to zero cleared the
  startup error. An earlier attempt to assert a populated provider list
  found the separate unsupported providers RPC on this host.
- From the isolated snapshot, `python3 scripts/kact/formal.py --output target/issues-formal-438`
  verified and replayed 306 SMT obligations and explored 257336 states across
  14 bounded TLA+ models. K source identity matched
  685f73dc1f6ef8440858a610abc9a14c73782ff06436c72caead3bd05ec282fd.

## Explicitly not claimed

No native GUI, Windows or Linux run, provider editor save, complete missing-default repair flow, or claim that all ACL syntax errors identify a field. The provider list still requires the local connections work.
