# Spirit motion and workspace visibility

macOS 27.2 arm64 Rust 1.99.1, Windows 11 x64 Rust 1.98.1. The existing idle motion only applied to enabled sidebar entries. Shared animation state now drives the header, sidebar, settings, picker and new conversation. Multiple simultaneous visible completions keep separate deadlines. Reduced motion stops animations. The new search regression initially returned .aster and src/.aster with both private files. It now returns only src/.aster.md. Workspace views omit internal directories below the chosen root. The underlying files, git status data, generic folder picker and explicit file access are unchanged.

## Checks

From apps/desktop ran the following commands. Temporary drivers in /tmp are local run records.

```sh
pnpm --dir apps/web typecheck
pnpm --dir apps/web test
pnpm --dir apps/web build
cargo build --locked -p aster-cli --all-features --bin aster-client
cargo build --locked -p aster-desktop --features tauri/custom-protocol
cargo fmt --all -- --check
cargo clippy --locked --workspace --all-targets --all-features -- -D warnings
cargo clippy --locked -p aster-core --all-targets --all-features --no-deps
cargo test --locked --workspace --all-features
bash /tmp/issue381/smoke.sh
node /tmp/aster-motion/motion.cjs "$PWD/../../target/debug/aster-acp"
node /tmp/aster-motion/video.cjs "$PWD/../../target/debug/aster-acp"
node /tmp/spirit-deep/combo.cjs "$PWD/../../target/debug/aster-acp"
python3 -u /tmp/star-art/ax/avatar.py "$PWD/../../target/debug/aster-acp"
```

All passed. Vitest 108 tests, Rust 462 passed and 13 ignored plus process fixtures. A fresh serve --port 0 and Chromium measured changing transforms for six faces and uploaded photo under five controlled states. The combo run used local HTTP streaming and observed idle, working, idle and confirmed completion, plus task, deletion and photo restoration. The recorded 19.32 s WebM used injected status updates. Agent-desktop operated a nonactivating WebKit panel without focusing it, checking sidebar, editor, enabling and disabling. The debug app bundle required ad hoc re-signing after binary replacement. codesign --verify --deep --strict passed.

Windows 4090 ran ui.ps1 on the current Desktop sources, building the renderer, aster-client and Aster with the same ACP used in the issue review. Both run.ps1 starscase and run.ps1 floatcase exited zero in the logged-in session using headless Chrome. The latter ran the same smoke script as macOS. Four groups on each platform covered 13 previews, folder creation, browser chat and TLS proxy. A real .aster fixture was absent from the tree while report.docx was visible. All nine Desktop models passed the previous TLC invocation with 83,022 distinct states.

## Explicitly not claimed

No animation timing proof, full native Tauri UI automation, Linux runtime, signed release or access restriction on .aster.
