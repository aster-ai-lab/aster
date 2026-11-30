# Core / ACP 9.3.6 and Aster CLI 0.4.6

> Note: `9.3.5` / `0.4.5` (`d499c237d`) did not publish as GitHub Releases because
> `qualify-code.yml` failed on the macOS `unattended_e2e` interactive test after
> `302e2f3c6`. `9.3.6` / `0.4.6` supersedes `9.3.5` / `0.4.5`, shipping all
> changes from `RELEASE_9.3.5.md` together with the first-principles TUI
> execution resilience hardening below.

## Core and ACP

- **First-principles `tool_effect_unresolved` lockout elimination**
  (`d2bd04af4`):
  - Pre-spawn refusals and pre-start cancellations in `bash`, `task`, and
    `tool_execution_runtime` now carry explicit `"command_started": false`, and
    cancellation settlement in `executor_tools.rs` honors `command_started == false`
    so unstarted invocations never leave phantom `UNRESOLVED_MUTATION`
    obligations.
  - Raised tool cancellation settle grace (`500ms` -> `6s`), added a bounded
    `rx` settle wait after abort, and preserved settled metadata on
    `Stop::TimedOut`.
  - Separated cleanly closed child failures (returning `Ok(ToolOutput::error)`
    with `changed_paths`) from genuinely incomplete capability close in `skill`
    and `task` (`TaskCapabilityCloseIncomplete`); added eager
    `validate_execution_available` on `task_control` and eager foreground
    unknown-agent validation in `task`.
  - Clarified `UNRESOLVED_MUTATION` stop-retrying guidance and `__parse_error`
    chunking hints (`edit` / `write(mode='append')`) in `receipts.rs`.
  - Fixed `agent_api::tests::background_subagent::live_background_does_not_forgive_another_prepared_invocation`
    by setting `pending.recovery = ToolRecoveryPolicy::NeverReplay`.
- **Bounded 3-stage tokenization & context-overflow recovery** (`d2bd04af4`):
  - Introduced closed-set `LlmErrorRecoveryKind::TokenizationFailure` and
    `ActorError::TokenizationFailure` for HTTP 400/422/500 tokenizer failures;
    `LiveCompletion::complete` runs Stage 1 sanitized payload retry
    (`messages` + `system` via `llm/sanitize.rs`, neutralizing NUL bytes,
    malformed Unicode, and tokenizer control tokens), Stage 2 `ContextOverflow`
    compaction escalation, and Stage 3 fail-closed without pointless
    non-streaming fallback.
  - Fixed OpenAI wire serialization (`convert_messages`) to avoid omitting
    empty content (`""`) and to split multi-block `ToolResult` messages into
    valid `role: "tool"` messages; added bounded `__parse_error` previews and
    bounded SSE `event.error` diagnostic logs.
  - Added 2-stage bounded emergency overflow compaction in `aster-effect`
    (`overflow_recovery_stage: u8`, `MAX_OVERFLOW_RECOVERY_STAGE = 2`,
    backward-compatible with `overflow_recovery: bool`) and CJK/non-ASCII 2x
    byte weighting in `token_estimation.rs` and `aster-effect`.
  - Enabled 30s TCP keepalive and 30s idle pool timeout in
    `reqwest_client_builder`.
- **Interactive completion & ACP test alignment** (`a1a0834a7`):
  - Aligned `unattended_e2e::an_interactive_launch_never_binds_the_gate_and_keeps_state_in_the_workspace`
    with the default interactive `CompletionPolicy::Advisory` (`EndTurn`)
    behavior introduced in `302e2f3c6`.
- **Included from `9.3.5`** (`302e2f3c6`, `2deacf605`, `3aa6b38eb`):
  - Interactive `CompletionPolicy::{ContractEnforced, Advisory}` and honest
    non-failing `CompletionTerminal::Unverified`.
  - Stopped background children settle workspace obligations via retained
    child logs (`aster-ai-lab/aster#359`).
  - Typed directory/removal observations and `-d` verification binding
    (`aster-ai-lab/aster#344`).

## Aster CLI

- Ships the matched `aster 0.4.6` + `aster-acp 9.3.6` pair integrating
  `aster-core 9.3.6`, sharing `BUILD_ID`, `SHA256SUMS`, and offline Model2Vec
  `embedding/` assets.
- `aster-pager` (`d2bd04af4`): `parse_http_status` now parses lowercase
  `"http 4xx/5xx"` error strings so HTTP errors display accurate status hints.
- Includes legacy HTTP+SSE MCP transport (`4a20ed857`, `aster-ai-lab/aster#343`)
  and `aster completions` closed-pipe regression coverage (`d4f8ad4af`) from
  `0.4.5`.

## Known pre-existing failures (not introduced by this release)

- `aster-mcp --lib` `grok_agent_id_header_rejects_invalid_session_id` expects
  the old `X-Aster Code-Agent-ID` header text while production uses
  `X-Aster-Agent-ID`.
- Three `fact_control::tests` stream-timeout tests and five `tools::task::tests`
  cases have pre-existing failures from `DEFAULT_MODEL_ATTEMPTS = 5` vs fixed
  test timeouts/step budgets.

## Delivery

Core remains a local Rust SDK. Core and ACP share version `9.3.6` and source tag
`aster-acp-v9.3.6`. Aster CLI uses `0.4.6` and source tag `aster-cli-v0.4.6`,
publishing the matched `aster` + `aster-acp` pair across macOS, Linux x86_64
and arm64 (glibc 2.31 plus static `linux-musl` and `linux-musl-arm64`),
`kylin-x86_64` alias, and Windows.

Both Core/ACP and CLI releases use `--latest=false` (desktop retains repository
Latest). `aster-cli-stable` and the compatibility `latest.json` on the desktop
Latest release are updated after publication.
[Release governance](../../../docs/release-governance.md)
