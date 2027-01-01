# Selected connector startup and shell path replay

Base a9cd9409a1b3a6e65f126583c336f9db10240e4f with desktop
1d448b68002c6690d39ceac65e98ddab6f74e91b, macOS arm64, K 0.9.3,
Python 3.13.18. Used isolated source exports to exclude unrelated
worktree and staged changes. Both builds used the pinned QuickJS source.

## Reproduction

- The base replay failed 3 of 71 cases. In
  `test_market_connector_start_failure_is_visible_before_inference` the
  missing executable returned an empty error list. A separate focused
  replay failed in 0.620 s. The production browser test also failed to
  find the error. ACP allows degraded startup unless explicitly asked to
  require successful initialization. The desktop now requests that policy
  only when starting a chat with an explicitly selected MCP server.
- In `test_gui_path` and `test_find_quoted_globs` the replay helper
  overrode the fixture's launch posture by requesting default permissions
  in session/new. The fixture now opens its own session to inherit the
  requested launch posture. The shared grader, commands, expected outputs,
  refusal checks and runtime permissions are unchanged. The five shell
  cases passed in 3.647 s, including broad deletion refusal and one-time
  review. The connector regression passed in 0.508 s.

## Verification

- From k, `k check apps/aster-desktop/main.k --offline` and
  `k build apps/aster-desktop/main.k --offline -o ../bin/aster-desktop-host`
  passed. Used the unchanged ACP built from the base with
  `k build apps/aster-acp/main.k --offline -o ../bin/aster-acp`.
  The base also passed `k test tests/<name>_test.k --offline --build --timeout 120 --require-tests --json`
  for scheduled_task (2), isolation (5), isolation_child (3), locale (1),
  permissions (13) and shell_risk (8).
- From apps/desktop/apps/web, with installed dependencies and matched
  package.json and pnpm-lock.yaml, ran `node scripts/check-i18n.mjs`
  (1505 keys in eight languages), `node_modules/.bin/tsc --noEmit`,
  `node_modules/.bin/vite build` and `node_modules/.bin/vitest run`
  (258 tests in 45 files). All passed.
- From the export root, set the following environment for the replays.

```sh
export ASTER_K_PAIR="$PWD/bin" ASTER_K_DESKTOP_HOST="$PWD/bin/aster-desktop-host"
export ASTER_WEB_ROOT="$PWD/apps/desktop/apps/web/dist" PYTHONPATH="$PWD/scripts/kact"
python3 -m unittest -v test_desktop_issue_replay test_desktop_codex_probe test_desktop_providers.Connections test_k_desktop_history test_k_session_commands test_k_mcp_recovery test_k_workspace_observation test_k_background_recovery test_k_retrieval_capacity test_k_shell_paths test_k_fresh_review test_desktop_rpc_matrix
```

- `python3 scripts/kact/desktop_rpc_matrix.py` classified 94 methods,
  78 implemented, 5 status, 11 unsupported and 0 missing.
- Ran `uv run --no-project --python 3.13 --with playwright==1.66.1 python <script>`
  with the production renderer and rebuilt K host. All eight committed
  flows passed under docs/evidence/code/2026-12-31-* for client-access
  (accounts_browser, codex_browser), desktop-directories (directories_browser),
  mcp-connectors (connector_browser), scheduled-tasks (task_browser),
  provider-discovery (provider_flow), startup-model (startup, diagnostic).
  The selected loopback tool ran successfully. Missing command startup
  displayed mcp_spawn_failed before any model call. Two additional local
  fixtures verified repeated prompt recall and focused/unfocused/refocused
  notification delivery (0, 1, 0) through a simulated window bridge.
- On the base, ran the Python evidence scripts audit_e2e.py,
  language_compaction_e2e.py and unreadable_bg_e2e.py. All three passed
  with isolated accounts and loopback providers.
- The final combined replay above passed 75/75 in 179.304 seconds.
  On the base, `python3 docs/evidence/code/2026-12-31-scheduled-tasks/schedule_replay.py`
  observed 1, 2, 3, 4, 5, 5 launches at six real one-minute boundaries
  across host restarts. The final two observations had no next deadline.
- `python3 scripts/kact/formal.py --output target/formal` passed on
  the base and on the fixed K source. The fixed export verified and
  replayed 306 SMT obligations and explored 257336 states in 14 bounded
  TLA+ models. Verified source SHA-256 against the report and candidate
  inventory, f9f7f6f962fa2396d2adfc180b4dba89939f4976685365b1c84e34ebed1c343f.

## Explicitly not claimed

No new Windows or Linux runs, native notification banners, signed app,
real account, third-party connector, paid inference or legacy Rust checks.
The bounded proofs do not cover arbitrary provider or connector behavior.
