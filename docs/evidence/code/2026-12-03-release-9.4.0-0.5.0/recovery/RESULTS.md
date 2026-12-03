# Recovery replay on the exact de402d9e pair

The local macOS arm64 pair reports `aster 0.5.0 (de402d9e518b)` and `aster-acp 9.4.0`. Both binaries reported `aster-cli-pair-v1:e8214a78333d61c7c0f44b1fb9f3eb60558f5007:aarch64-apple-darwin`. The replay used the unchanged historical driver, its existing VT100 decoder and clean per-case external temporary directories. [Identity](identity.json) · [Driver and decoder hashes](fixture-sources.sha256) · [Raw exits and durations](results.tsv)

- Confirmed child timeout returned complete effect evidence. The next append succeeded once and left exactly `continued`. The Goal slice stayed interrupted at the independent completion gate. [Known receipt](goal-timeout-known.json)
- Unknown child timeout returned incomplete evidence with two unresolved obligations. The next append was denied and `next.txt` remained absent. Cold reopen retained the pending `verify` item and disabled automatic resume. [Unknown receipt](goal-timeout-unknown.json)
- Cold loading and live reconnecting to a corrupt fact displayed `Session fact record is invalid. Automatic recovery stopped.`. Both PTY paths made zero additional model requests. Cold ACP load returned `-32602` and preserved the previously written fact bytes. [Cold load](corrupt.json) · [Reconnect](reconnect-corrupt.json)
- A cold active Goal exposed `verify` as pending. The subsequent prompt returned `cancelled`, the durable Goal stayed cancelled, and reopen returned the ordinary checklist without enabling active Goal resume. [Goal lifecycle](goal.json)

The separate raw historical `unknown` PTY check failed on its original Chinese-only assertion. The same decoded frame contained the English `Execution records need review before work can continue.`. The established supplemental check passed with the English reason, the pending mixed-language checklist, a denied append and zero added model requests. The intact raw output is retained on the external verification volume. [Assertion and frame excerpt](unknown-legacy-assertion.txt) · [English receipt](unknown-english.json)

## Explicitly not claimed

These receipts cover a local macOS pair, fixed loopback provider responses and a two-second child deadline. They do not qualify release archive bytes, other platforms, or broad recovery conditions.
