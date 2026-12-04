# Built-in document delivery

Studio PR 18 merged the verified signed commits `e2a4180d2` and `195f6e779` into Studio `main` at `7c7d6c513`. The parent gitlink follows that commit from `7bc08a8bc`. The source keeps the document assets and Office companion in complete and slim packages. Optional bundled components register in the background during startup. The macOS packager verifies the sealed updater ZIP and the application inside a read-only mount of the finished DMG. [Studio PR 18](https://github.com/aster-ai-lab/studio/pull/18)

A previously verified, locally notarized 0.2.5 macOS ARM64 candidate contained all 19 document files. The PDF engine read ten characters from the fixture PDF. The bundled Office executable read the expected marker from the synthetic `周报.docx`. A cold profile reached the workbench with zero sampled installation prompts and zero downloaded AIX archives. The signed Office and OCR bundles registered in the background. [Notarized candidate receipt](macos-notarized-startup.json)

The native Windows x64 archive verifier checked each installer digest before extraction. It rejected the published 0.2.4 NSIS for missing tenant, Office and document files. It accepted the retained 0.2.5 candidate with all 19 document files. The current Windows SSH process ran in session 0 with no signing key visible for code signing in its certificate stores. The native shortcut script requires Authenticode and an interactive clean Windows VM. [Issue #311](https://github.com/aster-ai-lab/aster/issues/311) · [Archive receipt](windows-candidate-archive.json) · [Windows prerequisites](windows-release-readiness.json)

The isolated parent checkout passed the Studio landing guard. On macOS ARM64, Studio passed 58 packaging tests, 24 Kylin delivery tests, 23 startup and dependency settings tests, 15 runtime component tests, 18 tenant tests and 3 Windows archive unit tests. Workspace formatting and focused Studio Clippy passed. The first packaging run lacked `target/debug/aster-use`. The rerun used the real retained packager binary from the native build. From the parent checkout, 47 release, manifest and workspace checks passed. Node 24.12.0 built 222 website pages and passed seven download checks after building the missing website output.

```sh
just studio-land-check
cargo fmt --all -- --check
cargo test --locked -p aster-studio --lib --no-default-features --features tenant-aster runtime_components::tests
cargo test --locked -p aster-studio --lib --no-default-features --features tenant-aster tenant::
cargo clippy --locked -p aster-studio --all-targets --no-deps --no-default-features --features tenant-aster
python3.12 -B -m unittest tests/release_governance.py tests/desktop_channel_manifest.py tests/runtime_component_locks.py tests/workspace_dependencies.py
```

## Explicitly not claimed

The notarized macOS package came from a broader local working checkout. The Windows candidate was unsigned. The hosted release signing inputs were unavailable during verification. A versioned 0.2.5 publication, official-channel update, and signed Windows shortcut launch remain pending.
