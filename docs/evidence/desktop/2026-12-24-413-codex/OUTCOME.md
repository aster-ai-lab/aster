# Codex language fidelity (#413)

On macOS arm64 each desktop checkout passed one native adapter fixture via
`cargo test --locked -p aster-agent-codex --test fake_app_server`.
The fixture receives Chinese input, sends two English command results and
a context-compaction event, then checks the exact follow-up request and
the Chinese final message delivered to the client. No runtime prompt change.

In each checkout `cargo clippy --locked -p aster-agent-codex --all-targets --no-deps`
and `cargo fmt -p aster-agent-codex -- --check` passed.
`just desktop-shared-check` verified 74 shared sources and both identities.
`python3 -B tests/desktop_shared.py` passed 4/4.

## Explicitly not claimed

No real GPT-6.3 inference, actual summarization, native window or proof
that model-generated answers retain the requested language.
