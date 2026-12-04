# ACP attachment media type

The published macOS ARM64 ACP 9.4.0 read the original 4,440-byte `component_0.png` from Terminal-Bench 4. The file contains valid WebP bytes. The native `read` tool sent those bytes as `image/png` and the validating loopback endpoint returned HTTP 400 `invalid_media`. The source file's SHA-256 stayed the same. [Native before and after receipts](native.json) · [Original task asset](https://raw.githubusercontent.com/harbor-framework/terminal-bench/v4.0.0/tasks/layout-config-recreation2/environment/data/components/component_0.png)

The standalone attachment reader and the `read` tool now share signature-first detection for PNG, JPEG, GIF and WebP. The same native request from the macOS ARM64 ACP extracted from the Apple-notarized Studio package declared `image/webp`, kept all 4,440 bytes and returned `end_turn` after the endpoint accepted it with HTTP 200. [Notarized package wire receipt](notarized-package.json)

The focused regression failed with `image/png` before the change. Afterward all 55 selected Core cases passed with Rust 1.97.1, including four conflicting image names, extension fallback, bounded reads and the native tool entry point. Locked Core Clippy and scoped formatting passed. Workspace formatting flags three existing Studio document-processing files.

```sh
cargo test --locked -p aster-core --lib -- llm::tests_file::multimodal_tests \
  tools::builtin::read::image_tests tools::builtin::read::batch_tests \
  tools::builtin::read::line_endings_tests
cargo clippy --locked -p aster-core --all-targets --no-deps
cargo fmt --all -- --check
```

## Explicitly not claimed

The native wire check used the original task asset on macOS ARM64 and a local validating provider. Acceptance by the historical provider and public distribution of the fixed binary were outside the run.
