# Core and ACP 9.5.0 and Aster CLI 0.6.0

- Aster Core removes the hardcoded 30-minute interactive wait ceiling and
  invalid `tokio::time::timeout` wrapping of `NO_INTERACTIVE_WAIT_TIMEOUT_MS`
  (`u64::MAX`) across `tool_confirmation`, `ask_user`, `ask_user_form`,
  `fact_control/executor_tools`, and recovery-path confirmations while keeping
  30 minutes as the default; adds `AgentSession::confirmation_policy()` and
  `AgentSession::set_confirmation_timeout_ms(timeout_ms)` for live atomic
  updates, and includes elapsed timeout seconds in timeout rejection output
  (#394 Core foundation).
- Aster ACP introduces the typed `ConfirmationTimeout` wire contract:
  - Accepts `_meta["aster/confirmationTimeoutSecs"]` on `session/new`,
    `session/load`, and `session/prompt` (positive integer seconds, or `0` /
    `null` for never-expire; fail-closed on invalid types/values).
  - Adds `aster/session/confirmation_timeout` (`HostMethod::ConfirmationTimeout`)
    to update a live session's confirmation wait timeout and synchronize it
    atomically with Core's `ConfirmationPolicy` across posture and model
    changes.
  - Attaches `_meta["aster/confirmationTimeout"]` (`{ timeoutSecs, neverExpires }`)
    to outbound `session/request_permission` and `_aster/form/request` calls.
  - Emits a terminal `ToolCallUpdate(Failed)` carrying
    `_meta["aster/confirmationTimedOut"]` when a confirmation, question, or form
    expires unanswered so clients can explain the cause and clear stale prompts
    (#394 ACP contract).
- Aster TUI (`aster` 0.6.0) renders live remaining-time / `[no timeout]` badges
  on permission cards without long file paths pushing risk or countdown badges
  off-screen, selectively evicts expired prompts by `toolCallId` on
  `_meta["aster/confirmationTimedOut"]` while preserving queued prompts and
  restoring stashed composer input, prints a clear timeout and continue/retry
  notice, and accepts optional `_meta` on `_aster/form/request` while preserving
  `deny_unknown_fields` for unknown keys.

CLI 0.6.0 includes the matching ACP 9.5.0 companion.
