# Per-request credential source and desktop client-access audit log (#410)

macOS arm64, K 0.9.3 offline, Python 3.13.
The isolated source export (`target/issue-audit-410`) excludes pending changes in the development checkout.

## Reproduction and results

- Added pure helpers `config::credential_source` and `config::request_host` in `k/packages/aster_core/config.k`.
- Recorded a secret-free `request.audit` event in the session effect journal (`k/packages/aster_core/agent.k`) before each `model::infer` call containing only `model`, `credential_source`, and sanitized `service_host` (never API keys, bearer tokens, headers, or prompt/response bodies).
- Appended bounded (`<= 262,144` bytes), private (`store::write_private`), secret-free `access_policy_updated` JSONL records to `<state>/access-audit.jsonl` in `k/apps/aster-desktop/data.k` whenever `clientAccess` or `strictIsolation` is updated.
- Built `target/issue-audit-410/aster-desktop-host` and `target/issue-audit-410/final-bin/aster-acp` with K 0.9.3 offline and ran:
  - End-to-end audit & secret-redaction test (`docs/evidence/code/2026-12-31-access-audit/audit_e2e.py`): passed — verified `request.audit` in ACP session journal (`model`, `credential_source: "configured"`, `service_host: "127.0.0.1"`) and `access-audit.jsonl` in Desktop state (grant, `strictIsolation`, revocation) with zero leakage of synthetic API key `sk-synthetic-secret-never-log-99999` or prompt body.
  - `DesktopReplay` client-access regressions (`test_client_access_independent_grants_and_revocation`, `test_client_access_revoke_next_turn`): 2/2 passed in 5.943s.
  - Formal verification (`python3 scripts/kact/formal.py --output target/issue-audit-410/formal-out`): passed — 306 SMT obligations verified and replayed, 257336 TLA+ states in 14 bounded models, `cert_verified: true`.

## Explicitly not claimed

No OS-level process sandbox for host shell/external agents, native Tauri GUI audit viewer, or real third-party account sign-in was verified.
