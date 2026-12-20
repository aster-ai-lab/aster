# Core and ACP 9.4.16 and Aster CLI 0.5.19

- Turn-0 auto-delegation no longer routes implicit `verification` subagents
  before any workspace mutation exists, strips both `Host execution protocol`
  and unattended `Host note` framing from routing input, and enforces
  `Bash(@mutating)` on `verification` and `code_review` policies so read-only
  verifiers cannot mutate workspace files via `bash` (#391).
- Unattended host admission now bounds distinct gate-bind cycles
  (`HOST_MAX_GATE_BINDS = 8`, fail-closed on exhaustion) with escalated
  anti-spin guidance, reports `completion_gate_continued` vs `host_gate_bound`
  independently, guides models away from writing fake `effect_digest` reports,
  and filters unambiguous tool backup/swap/bytecode byproducts (`*.FCBak`,
  `*.FCBak<n>`, `*.pyc`, `*.pyo`, `.DS_Store`, `.*.swp`, `.*.swo`, `*~`) out
  of mutation tracking while preserving user `*.bak` files (#392).
- Context compaction retains first-before / latest-after file identities
  reconstructed from durable receipts, stops accumulating standalone short
  assistant replies after their user turns have compacted, and preserves
  immutable read-only first-edit baseline snapshots (`baseline_file`) outside
  non-Git workspaces across repeated compactions (#393).
- Aster TUI (`aster` 0.5.19) completes source-aligned layout, interaction,
  scroll, and Markdown rendering improvements across Workflows, TasksPane,
  QueuePane, Dashboard, FeedbackModal, and narrow/wide viewports, including
  omitting dead `enter agent` shortcuts on empty workflow phases, preventing
  narrow roster label/model/duration collisions, and clearing stale button
  hit targets when panes empty or hide.

CLI 0.5.19 includes the matching ACP 9.4.16 companion.
