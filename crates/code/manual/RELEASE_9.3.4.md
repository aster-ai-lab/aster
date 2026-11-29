# Core / ACP 9.3.4 and Aster CLI 0.4.4

## Core and ACP

- **Long-horizon `/goal` evidence & verification reliability**:
  - Added bounded judge-evidence projection (`serialize_bounded_goal_evidence`) in
    `fact_control::goal_evidence` that strips duplicate `before`/`after` edit
    metadata, prioritizes mandatory mutation and verification receipts within
    the 64 KiB budget, and fails closed when mandatory receipts exceed the bound.
  - Added fail-closed native `verification` subagent structured report binding
    (`status`/`verdict` closed-set parsing with `effect_digest` binding and
    zero-tool / conflict refusal) plus the `cmake-default` (`ctest`) host
    verification preset.
  - Replaced generic catch-all evidence rejection with closed-set typed
    `GoalEvidenceRejection` codes and concise non-waiving feedback criteria,
    and emitted `StepStart`/`StepEnd` (`goal-verify:*`) around
    `check_achievement_with_usage_scoped` without altering `AgentEvent`.
  - Fixed `MutationLedger::observe_receipt_path` so `mutation_delta` /
    `effects_recorded` accurately records genuine workspace mutations while
    skipping unchanged, net-zero, and replayed receipts.
- **Workspace retrieval & multi-slice throughput**:
  - Added a deterministic per-file negative cache in
    `WorkspaceCatalogReconciler` (`TooManyChunks` / `BudgetExceeded`,
    invalidated on file change, removal, rebuild, or budget release) and
    suppressed no-op `persistent.publish` calls when `catalog_revision` is
    unchanged, cutting steady-state `aster-acp` RSS and eliminating repeated
    partial-index warning storms.
  - Decoupled `memory_retention` LLM extraction from the `/goal` multi-slice
    critical path via `AgentMemory`'s tracked `MemoryExtractionTicket` queue
    (`session.close()` drains all pending extractions with zero memory loss),
    reducing inter-slice handoff latency from multi-minute stalls to sub-second
    transitions.
- **Goal resilience, truncation recovery, and safe orphan reconciliation**:
  - Hardened goal planning idle/hard-ceiling timeouts, structured non-retryable
    goal refusal errors, concurrent turn-1 session title generation, and
    truncation/cache stability.
  - Wired `session.reconcile_goal_slices()` into ACP `/goal resume`: clean
    orphan slices with zero unsettled external tool effects reconcile safely and
    resume ticking, while slices with unsettled `NeverReplay` tool calls fail
    closed without mutating the fact log.

## Aster CLI

- Ships the matched `aster 0.4.4` + `aster-acp 9.3.4` pair integrating
  `aster-core 9.3.4`, sharing `BUILD_ID`, `SHA256SUMS`, and offline Model2Vec
  `embedding/` assets.
- **Terminal status-row visibility**:
  - Renders transient animated goal setup and step-verification activity
    (`Summarizing conversation context…`, `Preparing the goal plan…`,
    `Verifying goal step…`) on the terminal status row via
    `aster/goal/setup_activity`.
- **Graceful active-turn `/quit` settlement**:
  - Unified main-loop exit paths in `aster-pager` to send `session/cancel`
    (`trigger="quit"`, `cancelSubagents=true`) and wait boundedly (up to 3s;
    0 ms when idle) for in-flight turns to settle `aster.goal.slice.settled`
    before closing ACP, preventing clean user exits from stranding sessions in
    `Reconcile`.

## Delivery

Core remains a local Rust SDK. Core and ACP share version `9.3.4` and source tag
`aster-acp-v9.3.4`. Aster CLI uses `0.4.4` and source tag `aster-cli-v0.4.4`,
publishing the matched `aster` + `aster-acp` pair across macOS, Linux x86_64
and arm64 (glibc 2.31 plus static `linux-musl` and `linux-musl-arm64`), optional
`kylin-x86_64` alias, and Windows.

Both Core/ACP and CLI releases use `--latest=false` (desktop retains repository
Latest). `aster-cli-stable` and the compatibility `latest.json` on the desktop
Latest release are updated after publication.
[Release governance](../../../docs/release-governance.md)
