# Core and ACP 9.4.0 and Aster CLI 0.5.0

- The first task can generate a short session title while the turn runs. The terminal tab and session list use the title, and the terminal restores it when you reopen the session. The recent-session picker searches titles and original prompts.
- After a completed model turn, the empty composer can suggest one follow-up in the conversation's language. Tab or Right Arrow puts it in the editable draft. Enter sends the draft and Esc dismisses the suggestion.
- Fullscreen, inline, and Minimal share the existing title and composer controls. A suggestion from an older turn expires when a new turn starts.
- Goal progress shares the terminal status bar with Tasks, with the full checklist available through `/goal status`. The terminal keeps its interface copy in English and shows prompts, replies, and filenames in their original language.
- Compact input and sent-message spacing work at narrow widths. Expanded tool groups list individual calls, and successful commands show a short output preview where there is room.
- Strict worktree verification, forked tool history, and failed pre-spawn workspace-scan recovery retain the receipts needed for the next turn.

Core is distributed with the `aster-acp-v9.4.0` source and ACP release. CLI 0.5.0 ships the matching `aster` and `aster-acp` binaries with offline embedding assets. See the [release governance](../../../docs/release-governance.md) for platform and channel details.
