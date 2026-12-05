# Core and ACP 9.4.2 and Aster CLI 0.5.2

- Keep the fullscreen composer's outer margins aligned with sent messages in both normal and compact mode. Normal-height windows use the configured page margins. Short windows still make room for the conversation.
- Keep the blank row between reply status and composer when enabled. The message and composer keep their internal padding through typing, streaming, and window resizing. [Terminal verification](../../../docs/evidence/code/2026-12-05-tui-outer-margins/OUTCOME.md)
- Give the task list a plain header with a completion count. Short windows show the current task and its shortcut on one row. The shortcut bar shows the task filter when the list is focused.

Core 9.4.2 is the Rust SDK source at the `aster-acp-v9.4.2` tag and is embedded in ACP 9.4.2. CLI 0.5.2 ships the paired executables with offline embedding assets. [Release and update channels](../../../docs/release-governance.md)
