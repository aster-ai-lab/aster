# Core and ACP 9.4.7 and Aster CLI 0.5.8

- Align task-tracking (`update_plan`) and TUI `Tasks` lifecycle with coding-agent best practices so non-`/goal` sessions never burn read-only exploration budget or leave stale `Tasks 0/N` banners pinned after a turn finishes:
  - Exclude bookkeeping-only `update_plan` tool turns from `read_only_synthesis_rounds` accounting in both `fact_control` and `loop_runtime`, so read-only queries keep their full exploration budget and `update_plan` completion calls during `Spent` do not prematurely trip `Finalize (tools_offered=0)`.
  - Tighten `update_plan` tool description and repository workflow/contract prompts with explicit negative guidance (skip for read-only Q&A, explanations, or 1–2 step tasks) and live step-advancement / terminal-closure discipline.
  - Separate durable `/goal` checklists from ephemeral single-turn `update_plan` checklists in `aster-pager` (`TodoPane`) and `aster-pager-minimal`: auto-hide unfinished ephemeral checklists when a turn ends without fabricating completion (`Ctrl+T` preserves honest inspection until the next turn clears them), avoid auto-popping replayed idle ephemeral checklists on `session/load` (re-arming on `adopt_running_prompt`), and keep durable `/goal` checklists persistent across turns and replays.

Core 9.4.7 is the Rust SDK source at the `aster-acp-v9.4.7` tag and is embedded in ACP 9.4.7. CLI 0.5.8 ships the paired `aster` and `aster-acp` executables with offline embedding assets. [Release and update channels](../../../docs/release-governance.md)
