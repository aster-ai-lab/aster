# Aster Core and ACP 9.5.3 and Aster CLI 0.6.7

- **Enterprise LAN/VPC model provider support**: `model::private_lan_host()` admits
  loopback and explicitly configured RFC1918 IPv4 model endpoints (`10.0.0.0/8`,
  `172.16.0.0/12`, `192.168.0.0/16`) across `aster-core`, `aster-acp`, and
  `aster-desktop`, while keeping DNS-rebinding SSRF protection on public hostnames
  and blocking link-local metadata (`169.254.0.0/16`).
- **Core, ACP, and CLI Enterprise GA hardening**:
  - Fast-fail HTTP 429 billing quota exhaustion (`exceeded_current_quota_error` /
    `quota_exceeded`) without retry stalls while preserving backoff recovery for
    transient rate limits.
  - Hardened SemVer ordering in CLI tool version comparison, NUL-byte validation on
    MCP server commands, and PowerShell Unicode single-quote escaping (`U+2018..U+201B`).
  - Restored degraded MCP session open behavior by default unless
    `aster/requireAllMcpServers: true` is requested, and preserved resumable
    progress across consecutive interrupted model turns.
- **Harness & multi-turn reliability fixes**:
  - Background workspace observation retry (`#431`): extended `observe_settled()`
    12.8s recovery observation window to all settled exited background jobs
    (`status >= 0`).
  - Multi-turn reply language consistency (`#413`): anchored `run.reply_language`
    from user script at turn entry so multi-turn English tool outputs do not cause
    Chinese/Japanese/Korean conversations to drift to English.
  - Small-workspace observation fidelity: restored eager SHA-256 content hashing
    for readable files in small workspaces (`<= 64` items, `<= 1 MiB`) while
    keeping versioned deferral fallback for unreadable files.
- **Non-overfitting unattended execution & token optimizations**:
  - Extended `verification::read_report()` to cryptographically verify multi-file
    `read({"files":[...]})` and `batch([{"tool":"read",...}])` calls against disk
    SHA-256, and preserved `disk_content` verification after clean `bash` runs.
  - Pruned interactive-only tools (`ask_user`, `ask_user_form`,
    `draft_scheduled_task`, `computer_use`) from `--unattended` tool schemas,
    guided cohesive 1–2 stage goal planning, added markdown-fence tolerance in
    goal JSON parsing, and added token telemetry (`inputTokens`, `outputTokens`,
    `cachedReadTokens`, `totalTokens`) to `aster.result.json`.
