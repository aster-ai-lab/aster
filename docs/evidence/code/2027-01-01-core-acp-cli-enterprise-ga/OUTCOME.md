# Enterprise GA Qualification: `aster-core`, `aster-acp`, and `aster-cli` (2027-01-01)

## Scope & Fixes Landed

1. **`aster-cli` & `aster-acp-client` Deep Security/Reliability Audit (~19.8k LOC / 89 `.k` files)**
   - **`k/packages/aster_cli/tool_version.k` (`toolversion::order`)**: Fixed strict-weak-ordering cycle on SemVer 2.0.0 (`"1.0+build" < "1.0-alpha" < "1.0" < "1.0+build"`) via `char_rank()` (`'-'` -> `-1`, others -> `(c as i64) + 1`).
   - **`k/packages/aster_cli/mcp_config.k` & `k/packages/aster_core/connectors.k`**: Rejected NUL bytes (`0`) in MCP server `command` (preventing TOML `\u0000` argument truncation/injection).
   - **`k/packages/aster_cli/env_runtime.k` (`envrun::emit`)**: Doubled PowerShell Unicode single-quote delimiters (`U+2018..U+201B`, UTF-8 `0xE2 0x80 0x98..0x9B`) in `aster activate powershell` to prevent single-quoted string breakout.
2. **Billing/Quota Fast-Fail Hardening**
   - **`k/packages/aster_core/retry.k` (`inspect_error_body`)**: Classified `exceeded_current_quota_error` and `quota_exceeded` on HTTP 429 as non-retryable `billing_limit` with explicit message `"Model provider billing quota exceeded (HTTP 429)."`, eliminating the ~5-minute (`10 x 30s`) stall on exhausted provider quotas while preserving retry recovery on ordinary rate-limit 429s.
3. **Hermetic Lockfile & Multi-Platform Archive Qualification**
   - **`k/k.lock`**: Regenerated via `k lock --offline` and verified via `k lock --locked --offline` so `Pure K native archive qualification` passes across all 5 native targets (`linux-x64`, `linux-x64-musl`, `linux-arm64`, `linux-arm64-musl`, `win32-x64`).
4. **Enterprise GA Soak & Regression Suite**
   - **`tests/e2e/enterprise_ga_soak_e2e.py`**: Added hermetic + live verification covering CLI health, PowerShell Unicode quote escaping, HTTP 429 quota fast-fail, transient 429 recovery, 8-session / 24-turn concurrent ACP soak with `session/load` and RSS check, and live `~/.aster/config.acl` `kimi-03/k3.2-flash` fast-fail.

## Verification Commands & Observed Results

- **Host environment**: macOS `darwin-arm64`, K toolchain `v0.9.3 (runtime 2cc3ef25422c)`, clang `21.0.0`, Python `3.13` via `uv`.
- **Lockfile check**:
  ```bash
  k lock --locked --offline
  ```
  Result: exit 0 (`K_LOCK_VERIFIED_OK`).
- **Paired CLI + ACP build & runtime distribution verification**:
  ```bash
  GROK_COMMIT=<HEAD> uv run --no-project --python 3.13 python scripts/kact/tui_pair.py <out-dir>
  ```
  Result: exit 0; built paired `aster` + `aster-acp`, verified matching `--build-id`, `BUILD_ID`, `SHA256SUMS`, and `pair_runtime.runtime(..., distribution=True)`.
- **Formal verification (SMT + TLA+)**:
  ```bash
  uv run --no-project --python 3.13 python scripts/kact/formal.py --output <formal-out>
  ```
  Result: exit 0 — **306 SMT obligations verified and replayed, 257,336 TLA+ states in 14 bounded models**.
- **Native-compiled K unit tests**:
  ```bash
  k test --build --offline \
    tests/connectors_test.k tests/core_test.k tests/shell_risk_test.k \
    tests/download_test.k tests/agent_protocol_test.k tests/permissions_test.k \
    tests/turn_safety_test.k tests/provider_test.k tests/transport_test.k \
    tests/stream_test.k
  ```
  Result: exit 0 — **61 passed, 0 failed, 0 skipped**.
- **Enterprise GA soak & verification E2E**:
  ```bash
  uv run --no-project --python 3.13 python tests/e2e/enterprise_ga_soak_e2e.py
  ```
  Result: exit 0 — **10/10 passed**:
  - `cli_version_ok`: `true`
  - `cli_help_ok`: `true`
  - `cli_powershell_unicode_quote_escaped`: `true` (`$env:PS_TEST = 'safe’’;whoami'`)
  - `acp_initialize_ok`: `true`
  - `quota_429_fast_fail_under_3s`: `true` (`0.02s`)
  - `transient_429_recovers`: `true`
  - `soak_24_concurrent_turns_passed`: `true` (`24/24` turns in `0.74s`)
  - `soak_session_load_ok`: `true`
  - `soak_rss_bounded_under_256mb`: `true` (`4,864 KB` -> `19,008 KB`)
  - `real_kimi_03_succeeds_or_fast_fails_quota`: `true` (`0.51s` fast-fail on exhausted quota)
  - Lingering test process check: `ALL_CLEAN_ZERO_REMAINING`.

## Explicitly Not Claimed

- Local native runtime execution on Linux (`x64`/`arm64`, glibc/musl) and Windows (`x64`) was not executed directly on this macOS host; cross-target packaging and lockfile integrity are verified via GitHub Actions CI (`Pure K native archive qualification`, `Qualify aster-cli`, `Qualify aster`, `Cross-platform text`, `Rust`).
- Multi-hour endurance soak beyond the 8-session / 24-turn concurrent burst and live non-quota-exhausted `kimi-03/k3.2-flash` multi-turn completion (blocked externally by current API key billing quota) are not claimed here.
