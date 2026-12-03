# Automatic task titles and composer suggestions

The previous paired ACP returned `-32601` for `aster/suggestPrompt`. A separate TUI baseline could render injected suggestion text, but its production companion did not supply a suggestion. [Previous ACP receipt](previous-acp.json) · [Terminal baseline](pager/OUTCOME.md)

The matching development pair with shared build ID `aster-cli-pair-v1:076ece1d8800ce93c016e91c1d9a99f55d35a450:aarch64-apple-darwin` sent the generated Chinese title before returning the first main prompt. Three ordinary turns produced one title request and two suggestion requests. The second suggestion was deliberately held while a new user turn finished. ACP returned an empty suggestion for that older generation. It also returned empty after `/goal status`, before any turn, and on a duplicate request. A separate ACP process replayed the saved title and returned it through session catalog search with the original first prompt intact. The prior binary still loaded the same session transcript. [Native wire receipt](rollover-wire.json)

The later pair with shared build ID `aster-cli-pair-v1:fac6f67efd31893b59348f95c2612ad7edf62235:aarch64-apple-darwin` ran fullscreen, inline and Minimal in a real PTY at 96×28 and 68×18. Tab and Right Arrow inserted editable text without starting a model turn. Escape dismissed the offered text. Native macOS Terminal with FiraCode displayed the running title and the settled suggestion. A new process reopened the session by its generated title without a model request. [PTY matrix](pager/OUTCOME.md) · [Running title](pager/projection/fira/running-title.png) · [Narrow suggestion](pager/projection/fira/settled-narrow.png)

```sh
cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
cargo test --locked -p aster-core --lib session_folder::catalog::tests -- --test-threads=1
cargo test --locked -p aster-acp --lib follow_up -- --test-threads=1
cargo clippy --locked -p aster-acp -p aster-core --all-targets --no-deps
python3 -B docs/evidence/code/2026-12-03-tui-task-title-suggestion/verify_wire.py "$PAIR" --previous "$PREVIOUS_PAIR"
```

The focused Core catalog suite passed 27 tests. The ACP follow-up suite passed three. Core and ACP Clippy exited successfully with existing warnings. The terminal evidence records the separate Pager and Minimal checks. All local builds and fixtures used macOS ARM64, Rust 1.97.1 and scratch storage on `GXF-Q-8T`.

The committed plain-text frames omit end-of-line padding and trailing blank rows. The original bytes are in `target/issue-scratch/raw-evidence/task-title-suggestion`. Screenshots and paired build hashes are unchanged.

## Explicitly not claimed

These development-pair receipts use a deterministic loopback model. They do not establish suggestion quality across providers, native Windows/Linux terminal rendering or publication of the `0.5.0` and `9.4.0` release artifacts.
