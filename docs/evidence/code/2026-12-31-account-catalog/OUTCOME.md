# Account model catalog and import diagnostics (#439, #448, partial)

macOS arm64, Python 3.13.18, K 0.9.3, isolated target/issue-accounts-439.
The preceding stream-observation ACP lost eight models after an older
client refresh. Missing Cursor credentials produced no accountImportErrors
field. The new tests exercise the real ACP initialize response over stdio
with temporary homes, synthetic credentials and local model catalogs.

- In k, ran `k lock --offline`, `k check apps/aster-acp/main.k --offline`
  and `k build apps/aster-acp/main.k --offline -o ../bin/aster-acp`.
  The existing background.k copy warning remains.
- `k test tests/accounts_test.k --offline --build --timeout 120 --json`
  passed 4/4. There was no tests/config_test.k. Ran
  `k test tests/provider_test.k --offline --build --timeout 120 --json`
  against the provider configuration instead, 6/6 passed.
- With ASTER_K_PAIR pointing to bin and PYTHONPATH to scripts/kact,
  `python3 -m unittest -v test_k_cli_isolation test_k_mcp_recovery test_k_session_commands`
  passed 14/14 in 34.358 s. Cursor reported missing credentials, missing
  client and missing model list separately, then listed a model on recovery.
  Strict isolation retained no imported catalog and allowed session creation.
- Extended `python3 -m unittest -v test_k_cli_isolation` passed 3/3 in
  0.878 s. Nine models remained visible after a one-model refresh by
  the older version. Verified both explicit pins, unavailable version,
  second account isolation, unchanged client cache and exclusion of hidden
  models, synthetic account identifiers and unrelated fields from snapshots.
- Supplemental combined checkout check, including pending Desktop changes
  outside this commit. Under k, `k build apps/aster-desktop/main.k --offline -o "$d/aster-desktop-host"`
  and `k build apps/aster-acp/main.k --offline -o "$d/bin/aster-acp"` used
  d=target/issue-accounts-439/merged under the root. With ASTER_K_DESKTOP_HOST
  and ASTER_K_PAIR pointing to those outputs and PYTHONPATH=scripts/kact,
  `python3 -m unittest -v test_desktop_codex_probe.CodexProbe test_desktop_issue_replay.DesktopReplay test_desktop_providers.Connections -k codex -k versions -k enumerates -k isolation -k account -k client_access -k codebuddy -k cursor -k missing_file_default`
  passed 23/23 in 36.926 s with isolated fixtures.
- From the isolated snapshot, `python3 scripts/kact/formal.py --output target/issues-formal-accounts439`
  verified and replayed 306 SMT obligations and explored 257336 states across
  14 bounded TLA+ models. K source identity matched
  864294fc194a51351d3137a8213d8e048f8a7b6d4ff5d089b9ed7f3cfce3e94b.

## Explicitly not claimed

No real account login, installed-client compatibility, automatic client selection, GUI, Linux or Windows result. This commit covers the core and ACP catalog only. The combined checkout tests do not establish delivery of the remaining Desktop changes.
