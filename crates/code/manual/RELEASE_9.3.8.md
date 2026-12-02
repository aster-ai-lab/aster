# Core and ACP 9.3.8 and Aster CLI 0.4.8

## Recovery

- A timed-out verification subagent returns the effect observations it was able to settle during cancellation. The parent can continue after a complete observation. An unknown outcome keeps the original session recoverable and blocks further mutations until review.
- Loading a session with malformed facts stops automatic recovery and reports the reason. The fullscreen TUI displays the same reason when ACP reconnects, alongside the transcript it already retained.
- Cancellation releases a permanently stalled tool that declares itself read-only, idempotent, and cancel-safe. Other tools retain their settlement window.
- The Goal checklist shows the accepted open plan after reopening. Goal status cards retain the reason execution stopped. Reopening a cancelled Goal preserves its cancellation.

## Terminal

- The fullscreen composer uses a continuous background and leaves room for the cursor beside the empty prompt hint. Resizing preserves a draft and leaves more rows available for the transcript.
- Narrow terminals preserve subagent names and statuses. Path and label truncation respect terminal columns and grapheme boundaries. Wide file search preserves the preview when only one file matches.
- Rewinding keeps its confirmation readable on narrow screens.

## Distribution

Core and ACP share the `aster-acp-v9.3.8` release. Core remains an in-workspace Rust library. The `aster-cli-v0.4.8` archives include the paired `aster` and `aster-acp` binaries and offline embedding assets. The installed pair can be updated with `aster update` when the stable channel points to this version. The repository [release governance](../../../docs/release-governance.md) defines platform and verification requirements.
