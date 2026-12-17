# Desktop main integration, 2026-12-17

On macOS arm64, Desktop commit c1908c5 preserved all 57 local source and test files before merging 1ccc76f into the original main checkout. The two-parent merge ded3e81 retains the full Spirit workflows, scheduled plan mode, deletion feedback, model startup and approval changes. Of the 57 files, 46 match the recovered commit byte for byte. The other 11 combine folder selection with draft preservation, approval details in chat, eight locales and shared ACP discovery.

## Verification

- In apps/desktop, `cargo fmt --all -- --check` and `cargo test --locked -p aster-proto` passed. Regenerating the bindings left no unstaged changes.
- `cargo clippy --locked -p aster-core -p aster-proto -p aster-agent-acp --all-targets --all-features --no-deps` and `cargo clippy --locked --workspace --all-targets --all-features -- -D warnings` passed.
- The first build found duplicate provider keys added by both parents. After removing the duplicate copies, `pnpm --dir apps/web check:i18n` passed with 1,298 keys in 8 locales, `pnpm --dir apps/web build` passed and `pnpm --dir apps/web test` passed 147 tests in 20 files.
- At root, TLC 1.7.4 with `tlc2.TLC -workers 2 -metadir "$(mktemp -d)" -config NAME.cfg NAME.tla` from specs/tla completed all 15 Desktop and 3 Acp models without errors. This includes the restored Spirit chat, handoff, work and provider form models.
- `cargo test --locked --workspace --all-features` passed with 469 passed, 0 failed and 13 ignored in the Rust test summaries. The separate protocol generation run passed 189 tests.
- After the production web build and `cargo build --locked -p aster-cli --all-features --bin aster-client`, ran `ASTER_SMOKE_TLS_PROXY=1 TMPDIR=/tmp node apps/web/scripts/smoke.mjs` with CHROME_PATH pointing to the Playwright browser. All five groups passed, including Spirit Markdown and preview, project picker, group creation and management search, 13 file previews, folder creation, chat operations and HTTPS reconnection.

## Explicitly not claimed

This is a source integration on main. No new native packages, publication, Windows rerun, paid agent tests or proof beyond the bounded models. The earlier candidate's native startup observation did not establish acceptable cold model latency. No performance claim is made for this merge.
