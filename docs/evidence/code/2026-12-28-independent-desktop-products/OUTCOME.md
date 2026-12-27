# Independent desktop products

Local macOS arm64 checkout. Aster parent 7cf2f5fe1. Verified before publication. No release was built or published.

## Ownership

- Ran `git submodule update --init --remote -- apps/work`. ToWork HEAD and origin/main both resolved to 7b2b888029fb33f40c4ce2017efee5144b22fc26, already pinned by the parent.
- Ported the two local ACP changes from apps/desktop (179eeb65f) to apps/work. Preserved ToWork's live confirmation timeout updates and its identifier. Aster uses ai.aster.client and .aster/client. ToWork uses com.toyou.towork.client and .towork/client.
- Confirmed the clean Studio checkout at 4972a2260 was on the remote main history. Ran `git submodule deinit -- apps/studio` and removed the gitlink and registration. Removed three Cargo members, Studio-only build and checkout jobs, commands and guards. The retired parent release workflow remains an inactive signing test fixture. The current publish-desktop workflow remains active.
- Regenerated Cargo.lock via `cargo metadata --offline --format-version 1`. Verified `cargo metadata --locked --offline --format-version 1` and `just --list`. Parsed 13 active workflow YAML files with Ruby YAML.parse_file.
- Ran `python3.12 -B tests/release_governance.py` (20 passed) and `PYTHONPATH=scripts/kact python3.12 -B -m unittest -v test_local` (6 passed).
- Ran `just desktop-shared-check` (77 shared files, zero updates, both identities passed).

## ToWork checks

Ran from apps/work with Rust 1.100.1. The new test against unmodified ToWork failed with “YOLO published a tool approval” in `cargo test --locked -j 6 -p aster-agent-acp --test fake_acp`. After the port, `cargo test --locked -p aster-agent-acp --lib --test fake_acp` passed 29 unit tests and the fake ACP executable. The fake agent requested bash, bash (host) and edit, checked one-time replies, then offered only permanent access and received cancellation. The question still accepted free text. The test switched to default mode before the timeout case.

Ran `pnpm --dir apps/web install --frozen-lockfile`, `pnpm --dir apps/web typecheck` and `pnpm --dir apps/web check:i18n` (1,501 keys across eight locales). Initial web tests hit a 5s storeResync timeout and a stale Office dependency link into Studio. The initial build also failed on that link. Root Bun 1.4.2 frozen install exposed a stale apps/web entry in bun.lock. Restored the original lock after a local install and used the existing build command `bun install --no-save --filter @aster-ai-lab/office`. Tests passed with two workers and unchanged timeouts (253 across 44 files).

Bun applied the old Fortune Sheet core patch one line early in eight hunks, duplicating updateCell and causing a Vite parse error. Regenerated with `git diff --no-index --no-prefix a b` from pristine 1.0.4 and the output of Git applying the original patch. Patch payload unchanged. Reinstalled with the filtered Bun command. Verified the installed dist tree matched the Git result byte for byte with `diff -qr`. The production build `pnpm --dir apps/web build` then passed.

## Final verification

- In apps/work, `cargo fmt --all -- --check`, `cargo clippy --locked -p aster-agent-acp --all-targets --no-deps` and `cargo clippy --locked --workspace --all-targets --all-features -- -D warnings` passed. `cargo test --locked --workspace --all-features --no-fail-fast` reported 552 passed, 0 failed and 15 ignored, plus the successful standalone fake ACP suites.
- In each app, `pnpm --dir apps/web build` and `pnpm --dir apps/web test --maxWorkers=2` passed after the Office fix (44 files, 253 tests per app). Verified each dist/index.html title and compared its dist/favicon.svg with the corresponding public icon. Compared the added and removed lines of both ACP files using `git diff -U0` in each app. Both deltas matched. Neither app has other changed files.
- In the parent, `python3.12 -B tests/workspace_dependencies.py` passed 9 tests. The first workspace check after detaching Studio exposed an include_str! in the Rust reference ACP test. The test now supplies its own seven rules, fills the host guidelines character limit and checks transport and deduplication without reading Studio files.
- With Rust 1.97.1, Command Line Tools and SDKROOT set to the macOS 26.5 SDK, `cargo fmt --all -- --check` and `cargo check --locked --workspace --all-targets` passed, including capture. `cargo clippy --locked -p aster-acp --all-targets --no-deps` passed with warnings. The host_context.rs warning is for existing unused as_str at line 67, outside the changed test. `cargo test --locked -p aster-acp --lib host_text_lands_in_extra_and_keeps_the_budget_line` passed 1 test with 645 filtered out.
- Parent and both submodules passed `git diff --check`. The parent also passed `git diff --cached --check`. The parent pins the separately pushed Desktop commit 62a1ad4481b485cd647aa64287547923d6c95758 and ToWork commit 473787e7ca37899a27f0fadf109211ed8b6f0882.

## Explicitly not claimed

No Windows or Linux native run, live GUI, live agent or signed build. OS dialogs are outside the ACP test. No Studio history deletion or remote edits. Historical Studio-specific scripts and evidence are not a supported standalone build of Studio in this checkout.
