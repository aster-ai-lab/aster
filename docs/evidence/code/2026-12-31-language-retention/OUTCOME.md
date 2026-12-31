# Multi-turn tool call and compaction language retention (#413)

macOS arm64, K 0.9.3 offline, Python 3.13.
The isolated source export (`target/issue-lang-413`) excludes pending changes in the development checkout.

## Reproduction and results

- Added closed-contract locale validation (`agent::valid_output_language`: `zh-CN`, `en-US`, `ja`, `ko`) and language reinforcement helpers (`agent::language_reminder`, `agent::compaction_language`) in `k/packages/aster_core/turn.k` and wired `k/apps/aster-acp/protocol.k`.
- Updated `k/packages/aster_core/compaction.k` so both automatic and manual LLM compaction preserve the user's preferred response language (`run.reply_language`) while keeping code, identifiers, file paths, and commands verbatim.
- Updated `k/packages/aster_core/agent.k` so `FINALIZE`, `SYNTHESIZE`, and `summarize_refusal` host steering prompts reinforce `run.reply_language` after multi-turn tool outputs.
- Isolated K build (`target/issue-lang-413`):
  - `k test tests/locale_test.k --offline --build --timeout 120 --json`: 1/1 passed.
  - Built `final-bin/aster-acp` with K 0.9.3 offline.
  - End-to-end stdio ACP test (`docs/evidence/code/2026-12-31-language-retention/language_compaction_e2e.py`): passed — verified Chinese prompt -> English `read` tool output -> `_aster/compact_conversation` preserves `Write the summary in zh-CN` and `preserve the user's preferred response language (zh-CN)` -> short neutral follow-up (`"ok"`) still keeps `Keep the language fixed to zh-CN`.
  - Formal verification (`python3 scripts/kact/formal.py --output target/issue-lang-413/formal-out`): passed — 306 SMT obligations verified and replayed, 257336 TLA+ states in 14 bounded models, `cert_verified: true`.

## Explicitly not claimed

External Codex Harness and external GPT-6.3 model behavior were not executed locally.
