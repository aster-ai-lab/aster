# Workspace observation on large repositories (#431, #436)

macOS arm64, K 0.9.3, offline. Built in an isolated export of 98c6a7615
with only the observation changes. The previous ACP returned a generic
incomplete receipt and ignored the increased limit. The K content test
also failed to identify the budget before this change.

Set `workspace_observation_entries = 60000` in the trusted host ACL to
raise the default 50000 entry bound. Valid range is 50000 through 200000.
The path byte budget scales with it. File and content limits still apply.
Workspace configuration cannot raise this limit.

- Under k, `k lock --offline`, `k check apps/aster-acp/main.k --offline`
  and `k build apps/aster-acp/main.k --offline -o ../bin/aster-acp` passed.
  The compiler reported a copy warning in background.k.
- `k test tests/<name>.k --offline --build --timeout 120 --json` passed
  observation_limits_test (3), effects_test (16), unattended_recovery_test
  (2) and sdk_workers_test (2).
- `PYTHONPATH=scripts/kact ASTER_K_PAIR="$PWD/bin" python3 -m unittest -v test_k_workspace_observation test_k_background_recovery test_k_fresh_review test_k_session_commands test_k_shell_paths`
  passed 13 tests in 32.626 s. The isolated stdio ACP test uses a local
  scripted model and 50051 fixture entries. A successful foreground recovery
  between two denials survives both limits. At the default, incomplete
  observation is visible separately from command success. A clean background
  exit over budget stays unresolved. At 60000 both scans complete.
- From the isolated snapshot, `python3 scripts/kact/formal.py --output target/issues-formal-436final`
  verified and replayed 306 SMT obligations and explored 257336 states across
  14 bounded TLA+ models. K source identity matched
  1aeb6ffe54c24762025296352fe8168545273d3271aaf83604a7f2f2817f0a5a.

## Explicitly not claimed

No original Terminal-Bench replay, Windows or Linux run, guarantee for
persistent observation gaps, or proof of arbitrary filesystem behavior.
