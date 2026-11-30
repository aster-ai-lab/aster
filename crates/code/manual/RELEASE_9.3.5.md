# Core / ACP 9.3.5 and Aster CLI 0.4.5

## Core and ACP

- **Interactive completion policy split from contract enforcement**
  (`302e2f3c6`): added the closed-set
  `CompletionPolicy::{ContractEnforced, Advisory}` and the honest non-failing
  `CompletionTerminal::Unverified`. Ordinary interactive sessions without
  declared verification contracts settle unverified workspace mutations without
  failing the turn or injecting `test -f` prompts; runtime safety hazards
  (`ToolEffectUnresolved`, `observation_incomplete`, open background children,
  open external observations), Goal runs, unattended runs, `knowledge_compile`,
  and declared `verification_contracts` still fail closed. `PriorVerificationPending`
  now matches on the exact mutation ledger digest so read-only inspection turns
  under `ContractEnforced` are not reported as new mutations.
- **Stopped background children settle their workspace obligation**
  (`2deacf605`, aster-ai-lab/aster#359): a background sub-agent that failed or was
  cancelled after writing files left its `workspace-child` obligation in the parent
  permanently, so every later turn in the same session failed with
  `tool_effect_unresolved` for the same ids. `retain()` now requires a non-empty
  child log instead of `turn.complete`, records `child_terminal`
  `complete|interrupted`, and runs on the failure path too. The child's observed
  delta flows into the parent ledger as ordinary mutations (Unverified under
  Advisory; still requiring verification or a waiver under ContractEnforced).
  Empty child logs, incomplete observations, binding identity and log-cut
  validation are unchanged.
- **Worktree directories settle through typed observations**
  (`3aa6b38eb`, aster-ai-lab/aster#344): existing directories record `persisted`
  instead of going down the regular-file diagnostic path, removals record a new
  `absent` observation, and existence checks bind `test -d` / `[ -d ]` / `[[ -d ]]`
  with the same path-boundary matching as `-f`/`-e`. A removal still requires a
  complete after-state bound to the original call.

## Aster CLI

- Ships the matched `aster 0.4.5` + `aster-acp 9.3.5` pair integrating
  `aster-core 9.3.5`, sharing `BUILD_ID`, `SHA256SUMS`, and offline Model2Vec
  `embedding/` assets.
- **Legacy HTTP+SSE MCP servers**
  (`4a20ed857`, aster-ai-lab/aster#343): `aster-mcp` gained a controlled legacy
  SSE transport (GET `text/event-stream`, `endpoint` event naming the message
  POST URL, rmcp lifecycle over that pair, saved headers on both legs, HTTP(S)
  only, same-origin message endpoint, bounded event size and queue). `mcp doctor`
  no longer probes `type: sse` entries with the Streamable HTTP handshake. OAuth
  browser flows for legacy SSE are out of scope.
- **Regression coverage**: `aster completions` with a closed pipe across five
  shells (`d4f8ad4af`), tightened closed-issue regressions for #332 and #346.

## Known pre-existing failures (not introduced by this release)

- `aster-core` `agent_api::tests::background_subagent::live_background_does_not_forgive_another_prepared_invocation`
  fails on the `302e2f3c6` baseline and remains failing; it is unrelated to #359.
- `aster-mcp --lib` `grok_agent_id_header_rejects_invalid_session_id` expects the
  old `X-Aster Code-Agent-ID` header text while production uses
  `X-Aster-Agent-ID`.

## Delivery

Core remains a local Rust SDK. Core and ACP share version `9.3.5` and source tag
`aster-acp-v9.3.5`. Aster CLI uses `0.4.5` and source tag `aster-cli-v0.4.5`,
publishing the matched `aster` + `aster-acp` pair across macOS, Linux x86_64
and arm64 (glibc 2.31 plus static `linux-musl` and `linux-musl-arm64`), optional
`kylin-x86_64` alias, and Windows.

Both Core/ACP and CLI releases use `--latest=false` (desktop retains repository
Latest). `aster-cli-stable` and the compatibility `latest.json` on the desktop
Latest release are updated after publication.
[Release governance](../../../docs/release-governance.md)
