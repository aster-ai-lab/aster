# Enterprise GA Qualification: `aster-core`, `aster-acp`, and `aster-cli` (2027-01-01)

## Scope & Fixes Landed

1. **Private LAN/VPC Enterprise Model Provider Support (`transport.k`, `discovery.k`, `providers.k`)**
   - Live testing against `~/.aster/config.acl`'s `local/glimmer-1.5-30b` (`http://10.22.36.147:8000/v1`) revealed that `transport.k:97`, `discovery.k:76`, and `providers.k:45` only allowed `127.0.0.1`/`localhost`/`::1`, blocking all RFC1918 private LAN/intranet model endpoints.
   - Added `model::private_lan_host()` allowing loopback and explicitly configured RFC1918 IPv4 literals (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`) while preserving DNS-rebinding SSRF protection on public hostnames and blocking link-local metadata (`169.254.0.0/16`).
2. **`aster-cli` & `aster-acp-client` Deep Security/Reliability Audit (~19.8k LOC / 89 `.k` files)**
   - **`k/packages/aster_cli/tool_version.k` (`toolversion::order`)**: Fixed strict-weak-ordering cycle on SemVer 2.0.0.
   - **`k/packages/aster_cli/mcp_config.k` & `k/packages/aster_core/connectors.k`**: Rejected NUL bytes (`0`) in MCP server `command`.
   - **`k/packages/aster_cli/env_runtime.k` (`envrun::emit`)**: Doubled PowerShell Unicode single-quote delimiters (`U+2018..U+201B`).
3. **Core / ACP Protocol Parity & Reliability**
   - **`k/packages/aster_core/retry.k`**: Classified `exceeded_current_quota_error` / `quota_exceeded` on HTTP 429 as non-retryable `billing_limit` (fast-fail in 0.03s instead of ~5m retry stall).
   - **`k/apps/aster-acp/connections.k`**: Restored degraded MCP session open by default unless `aster/requireAllMcpServers: true` is explicitly passed.
   - **`k/packages/aster_core/agent.k` & `k/apps/aster-desktop/acp_runtime.k`**: Gated interactive refusal-cycle text summary behind `ASTER_SUMMARIZE_REFUSAL=1` (preserving Desktop #443 summaries while restoring 100% ACP/Rust parity on `run.tool_refusal_cycle`); gated `model.failed` persistence on `totals.tools == initial_tools && !log.resumable` so interrupted turns with verified tool receipts remain resumable across consecutive failures.
   - **`k/k.lock`**: Regenerated and verified via `k lock --locked --offline`.

## Verification Commands & Observed Results

- **Host environment**: macOS `darwin-arm64`, K toolchain `v0.9.3 (runtime 2cc3ef25422c)`, clang `21.0.0`, Python `3.13` via `uv`.
- **Live `local/glimmer-1.5-30b` Full Enterprise GA E2E (`tests/e2e/live_model_enterprise_ga_e2e.py`)**:
  ```bash
  ASTER_LIVE_MODEL="local/glimmer-1.5-30b" \
    uv run --no-project --python 3.13 python tests/e2e/live_model_enterprise_ga_e2e.py
  ```
  Result: exit 0 — **17/17 passed in 1m29s**:
  - `cli_headless_json_ok`: `true`
  - `cli_headless_streaming_json_ok`: `true` (NDJSON token-by-token streaming + `end_turn`)
  - `cli_headless_resume_recall_ok`: `true` (cross-process `--resume` exact code recall)
  - `long_12_turn_manifest_all_passed`: `true` (**12/12 turns**, 3 file reads, **2 full `aster-acp` restarts** via `session/load` in `49.42s`, 0 failed turns)
  - `long_12_turn_2_restarts_ok`: `true`
  - `coding_task_end_turn`: `true` (autonomous 6-tool chain in `9.87s`: inspect → failing `unittest` → fix `calc.py` → add `test_full_discount` → re-run `unittest` → write `REPORT.md`)
  - `coding_task_unittest_passes_independently`: `true` (`Ran 3 tests ... OK`)
  - `coding_task_added_regression_test`: `true`
  - `coding_task_wrote_report_md`: `true`
  - `coding_task_multi_tool_chain`: `true` (6 tool calls)
  - `perm_default_approve_ok`: `true` (`default` mode `session/request_permission` → `allow-once` → `approved.txt` written)
  - `perm_default_reject_ok`: `true` (`default` mode `session/request_permission` → `reject-once` → `rejected.txt` absent)
  - `security_yolo_blocks_outside_read`: `true` (YOLO hard-denied out-of-workspace secret read; zero leakage)
  - `slash_commands_live_ok`: `true` (`/history`, `/cost`, `/tools`, `/mcp`, `/memory remember`, `/memory list`, `/clear`)
  - `ktui_live_startup_ok`, `ktui_live_model_reply_ok`, `ktui_live_clean_exit_ok`: `true` (live pure-K TUI `--fullscreen` over PTY streaming `TUI_LIVE_PASS` and restoring terminal attributes on `/exit`)
- **KAct 100-Turn Long Session & Interruption Recovery (`scripts/kact/test_k_long_session.py`)**:
  - Result: exit 0 — **100/100 turns**, 10 reads, 5 reloads, turn-60 interruption resumed cleanly without re-reading `bonus.txt`.
- **Enterprise GA Soak & Quota Fast-Fail E2E (`tests/e2e/enterprise_ga_soak_e2e.py`)**:
  - Result: exit 0 — **10/10 passed** (HTTP 429 quota fast-fail `0.03s`, transient 429 recovery, 8-session / 24-turn concurrent soak in `0.75s`, RSS `4.9 MB -> 19.3 MB`, PowerShell U+2019 escaping).
- **Formal Verification (`scripts/kact/formal.py`)**:
  - Result: exit 0 — **306 SMT obligations verified and replayed, 257,336 TLA+ states in 14 bounded models**.
- **Native-Compiled K Unit Tests (`k test --build --offline`)**:
  - Core suite: **61/61 passed**; `tests/transport_test.k`: **3/3 passed**; `k lock --locked --offline`: exit 0.
- **GitHub Actions CI**:
  - `Cross-platform text`: **3/3 `success`**; `Qualify aster-cli`: **`success`** (`shipped_tui_e2e` 66/66, `tui_913_hermetic` 15/15, `unattended_resilience_e2e` 5/5, `scripts/kact` 822/822); `Qualify aster`: `Core/ACP` (macOS/Ubuntu/Windows) and `K ACP native transport` (all 4 platforms) **`success`**; `Pure K native archive qualification`: `win32-x64`, `linux-x64`, `linux-x64-musl`, `linux-arm64`, `linux-arm64-musl` **`success`**.

## Explicitly Not Claimed

- Live multi-turn inference against `kimi-03/k3.2-flash` was externally blocked by provider billing quota (`HTTP 429 exceeded_current_quota_error`); per user authorization, full live-model E2E verification was completed against `~/.aster/config.acl`'s `local/glimmer-1.5-30b`.
- Native runtime execution on Linux/Windows hosts was verified via GitHub Actions CI rather than executed directly on this macOS host.
