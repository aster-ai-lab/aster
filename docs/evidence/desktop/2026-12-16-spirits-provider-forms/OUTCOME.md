# Desktop local assistants and provider forms

2026-12-16, macOS arm64, Desktop Rust 1.99.1, Node 26.13.1, pnpm 12.18.0. The parent workspace uses its pinned toolchain.

## Parent workspace

- `cargo fmt --all -- --check` passed.
- `cargo test --locked -p aster-acp --bin aster-acp` passed 19 tests including the provider metadata projection. The CLI flag `--list-provider-settings` prints one JSON object per supported connection, with presence flags for credentials and extra headers.
- `cargo clippy --locked -p aster-acp --all-targets --no-deps` completed with existing warnings including mutex guards across await in tests.
- `cargo check --locked --workspace --all-targets` and `cargo check --locked -p aster-core --features ci-all,deep-live` passed with warnings using the Command Line Tools macOS 26.5 SDK.
- Built the actual companion with `cargo build --locked -p aster-acp --bin aster-acp`.

## Desktop checkout

- `cargo test --locked --workspace --all-features` passed 458 tests with zero failures and 13 ignored, including the provider overlay validation and assistant directory tests in the passing set.

- `pnpm --dir apps/web check:i18n` passed for 1,185 keys in eight languages. `pnpm --dir apps/web test` passed 92 tests in 15 files.
- `cargo fmt --all -- --check` and `cargo clippy --locked --workspace --all-targets --all-features -- -D warnings` passed.
- Built with `pnpm --dir apps/web build` (type check and production bundle) and `cargo build --locked -p aster-cli --all-features --bin aster-client`.

## Browser scenarios

From apps/desktop, temporary Playwright drivers ran `node /tmp/pform/run.cjs "$PWD/../../target/debug/aster-acp"` and `node /tmp/pform/chat.cjs "$PWD/../../target/debug/aster-acp"`. Each staged the two debug executables together in a temporary app directory, launched the client as `Aster serve --port 0` with ASTER_WEB_DIR set to the newly built apps/web/dist, and used headless Chromium. Each used a new ASTER_HOME and separate synthetic ACP configuration. No physical input or foreground activation.

1. Edit a native URL, check missing environment feedback, add header references and restart. Verify the original ACL is unchanged. Save a custom provider with a synthetic key, check overlay and client config for plaintext, reopen model settings to verify 32000 context and 4096 output, then switch to no authentication. Open the OpenAI preset, inspect 1280 and 760 pixel layouts and check document width. Create a spirit from the sidebar, bind a task, restart, verify AGENTS.md and the new conversation directory.
2. Use a synthetic key in the macOS credential store, restart, send a message from the spirit and run its daily task using Run now. The loopback model received two streamed prompts at the edited URL. Both contained the expected manual instructions and used the expected test credential. Switch back to the environment variable. An earlier isolated HOME without a default keychain produced a visible store error and retained the form. Successful runs used the normal macOS keychain with temporary test entries.

## Explicitly not claimed

No native agent-desktop run, Windows or Linux runtime checks, cloud inference, Codex live call, wall-clock scheduler wait, automated memory capture, external messaging, formal verification, signing, or release for this change. The browser drivers and screenshots are machine-local. A provider can transmit instructions to its configured endpoint.
