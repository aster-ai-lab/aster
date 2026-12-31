# Unattended fresh review (#430)

macOS arm64, K 0.9.3. The original local replay's sixth request still
advertised 29 tools and contained no compaction prompt. The new regression
runs separate read attempts after the initial writes and checks the actual
compaction instruction and absence of offered tools. On 2daaeca9e all three
cases preserved history but lacked a diagnostic fact.

From the isolated source snapshot under target/issue-review-430, with
ASTER_K_PAIR pointing at its bin directory and PYTHONPATH at scripts/kact:

- From k, `k lock --offline`, `k build apps/aster-acp/main.k --offline -o ../bin/aster-acp`
  and `k test tests/admission_test.k --offline --build --timeout 120 --json`
  succeeded, 1 test passed.
- `python3 -m unittest -v test_k_fresh_review test_k_session_commands test_k_shell_paths`
  passed 9/9. Empty text, an unexpected write request and a 65537-byte
  summary each produced one reason-only compaction.skipped fact. No invalid
  summary replaced the earlier tool results. The write in the rejected
  response did not execute. Each unattended result was successful.
- The first formal run lacked the TLA+ archive. The full rerun used ASTER_TLA_JAR and ASTER_JAVA for the pinned tools.
- From the isolated snapshot, `python3 scripts/kact/formal.py --output target/issues-formal-430b`
  verified and replayed 306 SMT obligations and explored 257336 states across
  14 bounded TLA+ models. K source identity matched
  fe06c2e0e5d57c02a3905e8169be67a734deee9625381f78041ddf5250643b89.

## Explicitly not claimed

No live provider, external benchmark, non-macOS runtime or proof of every
model response. The formal report covers the existing bounded models.
