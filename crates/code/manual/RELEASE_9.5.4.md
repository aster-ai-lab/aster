# Aster Core and ACP 9.5.4 and Aster CLI 0.6.8

- **Long-horizon compaction resilience (P0)**:
  - `context::compact()` and `context::manual()` now classify compaction model
    failures explicitly (`summary_issue()`) and degrade cleanly to a bounded,
    UTF-8-safe deterministic tail snapshot (`mode: "deterministic_fallback"`,
    preserving sealed obligations) instead of aborting long-running sessions
    with `-32603 Invalid model summary` when a model returns an empty or
    malformed summary.
- **Unattended verification gate convergence (P0)**:
  - `admission::bind()` caps verification nudges at 3 and terminates cleanly
    (`end_turn`) on bind cap or repeated `effect_digest` instead of aborting
    with `-32603 Repeated or excessive host admission digest`.
- **Shell risk & unattended execution policy accuracy**:
  - Admitted static, traversal-free, non-glob subdirectories beneath the active
    workspace root (including macOS `/private/var/...` and `/private/tmp/...`
    aliases) for `rm -rf` cleanup (e.g. `rm -rf /app/__pycache__`), while
    keeping workspace roots, globs, traversals, and external targets blocked.
  - Narrowed inline interpreter `-c` matching to short flags so long options
    such as `node --check` are not flagged, and admitted standalone inline
    interpreter commands in `--unattended` YOLO mode consistently with heredocs
    while preserving interactive approval prompts.
  - Admitted read-only absolute-path globs on non-sensitive targets (e.g.
    `grep -l ... /proc/[0-9]*/cmdline`) and workspace-internal globs, while
    hardening `sensitive()` with `ends_with(part, ".env")` to block `*.env`.
- **Patch & ACP protocol polish**:
  - `patchtext::apply()` now supports unique forward-matched bare `@@` and
    `@@ <section>` context-only hunk headers, failing closed with explicit
    diagnostics on missing or ambiguous matches.
  - ACP `initialize` now emits `agentInfo: {"name": "aster-acp", "version": "9.5.4"}`
    for ACP clients and desktop hosts.
