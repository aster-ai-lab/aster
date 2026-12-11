# Core and ACP 9.4.6 and Aster CLI 0.5.7

- Eliminate remaining false `tool_effect_unresolved` / `background-evidence` / `background-terminal-unbound` session locks caused by background builds, background subagents, and uncancellable child watches:
  - Derive `background.output` (`event: exited`) `changed_paths` strictly from `effects.changes` (matching `subagent.settled`) so successful background builds modifying >`MAX_TOOL_EFFECT_PATHS` (4,096) files emit aligned `changed_paths: []` alongside `effects.budget_exceeded: true` instead of failing `paths_match` in `fact_control/receipts.rs` and permanently locking the session.
  - Stop writing malformed/unbound `background.output` facts when `background_scope().spawn_task` refuses admission before a worker starts: settle the in-memory `BackgroundTask` via `finish_unstarted`, emit paired `SubagentEnd`, and return `command_started: false`.
  - Allow `subagent.settled` facts with `effects.budget_exceeded == true` and zero `unresolved_external_operations` to settle `workspace-child` debt while keeping genuine observation gaps (`budget_exceeded == false`) fail-closed.
  - Raise background settlement grace (`BG_GRACE`) from `2s` to `4s` (strictly below `DEFAULT_SCOPE_CLOSE_TIMEOUT` 6s) and post-exit `observe_budget` from `1,200ms` to `3,200ms` so large monorepo `git status` observations settle cleanly instead of timing out into `BackgroundDisposition::Unknown`.
  - Eliminate the remaining four uncancellable production `Watch::start` sites (`porcelain::begin_workspace_child_cancellable`, `task`, `skill`, and `bash` detached-job start) with pre-spawn cancellation fast-settlement (`command_started: false`).

Core 9.4.6 is the Rust SDK source at the `aster-acp-v9.4.6` tag and is embedded in ACP 9.4.6. CLI 0.5.7 ships the paired `aster` and `aster-acp` executables with offline embedding assets. [Release and update channels](../../../docs/release-governance.md)
