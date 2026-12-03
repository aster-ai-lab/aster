# Core and ACP 9.3.10 and Aster CLI 0.4.11

- The terminal status bar shows the current Goal state. It also shows progress when Tasks is collapsed. The transcript keeps outcomes and reasons to act. `/goal status` shows the full checklist on demand.
- Terminal interface text is English. Prompts, model replies, checklist text and paths keep their original wording.
- An empty follow-up composer during a turn uses one row. The draft keeps its inset, and sent messages have breathing room in fullscreen even with compact chrome.
- Expanded tool groups show their member calls at a glance. Successful commands show a short output preview when there is room, with the full result one expansion away.
- Strict verification recognizes successful Git worktree creation and deletion when the command receipts and the observed directory identity agree.
- A same-workspace session fork preserves structured tool calls and results, including around context compaction. The child can continue independently after a cold reopen.
- A macOS sandbox workspace scan that fails before Bash starts records the failed attempt without leaving an unresolved command effect.

Core is available in the [`aster-acp-v9.3.10`](https://github.com/aster-ai-lab/aster/releases/tag/aster-acp-v9.3.10) source and ACP release. The [CLI 0.4.11 release](https://github.com/aster-ai-lab/aster/releases/tag/aster-cli-v0.4.11) ships the matching binaries and offline embedding assets. See the [release governance](../../../docs/release-governance.md) for platform and channel details.
