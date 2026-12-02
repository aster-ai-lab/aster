# Core and ACP 9.3.9 and Aster CLI 0.4.10

## Terminal rendering

- Fullscreen inputs use a continuous background with blank padding above and below the draft. Short terminals conserve transcript space, and resizing keeps the text and cursor in place.
- Tasks shows the live Goal checklist. Automatic Goal reports show progress and reasons for stopping. `/goal status` still shows the full checklist, including completed and cancelled steps where applicable.
- Long model names can shorten to leave room for token usage and mode indicators. Minimal mode keeps contextual actions and the transcript shortcut together on narrow terminals.
- Wide `/resume` shows details for the selected session. Narrow `/config` keeps the context window and default-model marker visible. The `/context` warning wraps around complete command names and uses the same usage threshold as the header.
- The tool card shows shell output during execution, even when a command prints a short burst and then pauses. The final command result continues to come from the execution receipt.
- Thinking summaries stay with their prompt in fullscreen conversation history. The existing expand action shows the full rendered block.

## Distribution

Core and ACP share `aster-acp-v9.3.9`. Core is available as a Rust library in the tagged source. The versioned `aster-cli-v0.4.10` archives ship a matching `aster` and `aster-acp` pair with offline embedding assets. The repository [release governance](../../../docs/release-governance.md) defines the packaging and channel rules.
