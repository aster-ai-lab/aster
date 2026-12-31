# Explicit startup model repair (#438)

macOS arm64, K 0.9.3, Python 3.13, Chrome and Playwright 1.66.1.
The isolated candidate under target/issue-startup-438 excludes unrelated
worktree changes. See also the catalog-errors and provider-discovery
evidence for the earlier zero-limit and diagnostics fixes.

The first regression returned success for a missing default and failed
with KeyError on the expected error. After fixing the host lookup, direct
RPC repair worked, but the browser still had no choices. The ACP helper
could see both models when invoked directly. The host now passes the ACL
path explicitly and converts the companion's JSON lines into an array.
Only missing_default_model offers the startup selection in local settings.

- From k, ran `k lock --offline`, `k check apps/aster-desktop/main.k --offline`
  and `k build apps/aster-desktop/main.k --offline -o ../aster-desktop-host`.
  Also checked the combined checkout with the pending client preferences.
- From apps/web, `node scripts/check-i18n.mjs`, `node_modules/.bin/vitest run`
  (257/257), `node_modules/.bin/tsc --noEmit` and
  `node_modules/.bin/vite build` passed. `just desktop-shared-check` at
  repository root verified 95 shared sources and both product identities.
- Built the pair with `python3 scripts/kact/tui_pair.py target/pairStartup`.
  With ASTER_K_PAIR set to target/pairStartup/bin, ASTER_K_DESKTOP_HOST
  set to the built host and PYTHONPATH set to scripts/kact, ran
  `python3 -m unittest -v test_desktop_providers.Connections test_k_desktop_history test_k_session_commands test_k_mcp_recovery`.
  Passed 22/22 in 75.520 s, including invalid arguments, clearing the
  override, provider discovery, history and MCP recovery.
- With those same paths, ran `uv run --no-project --python 3.13 --with playwright==1.66.1 python <script>`
  for startup.py, diagnostic.py and the preceding provider-discovery/provider_flow.py.
  All three passed. Desktop 9a23344 was exported under apps/web for the
  first two scripts, with apps/desktop/apps/web pointing to that build for
  the third. The retained scripts use the checkout renderer path.
  Each fixture launched `aster-desktop-host serve --port 0`, checked
  the executable via ps and loaded the production bundle in headless
  Chrome. The repair persisted through restart, the second model received
  the loopback request, and the original ACL text was unchanged.
  The invalid limit showed its field and filename on both pages without
  a repair prompt. Zero limits survived editor save and reload.
- From the isolated snapshot, `python3 scripts/kact/formal.py --output target/issues-formal-startup438`
  verified and replayed 306 SMT obligations and explored 257336 states across
  14 bounded TLA+ models. K source identity matched
  56b168da5cf062efa33bf00b3e2cc676148ce969d6eeb64aefe20c3f3e0b215f.

## Explicitly not claimed

No signed Finder/Dock launch, reproduction of the reporter's private catalog, real provider traffic, Windows or Linux run, or proof of the UI by the bounded models.
