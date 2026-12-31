# Built-in Mandarin dictation for Aster and ToWork

Both clients submit 16 kHz mono PCM16 WAV segments through `voice.transcribe`.
The Desktop Host sends the decoded bytes to the adjacent `kasr-desktop`
executable on stdin. Each process loads the embedded Chinese weights and
returns text and elapsed milliseconds. No model folder, model selection,
transcription URL or postprocessing URL is consulted. The settings API accepts only current fields.
Users can review and edit the transcript before sending it.

The independent K helper, model hash, provenance and license are in
`third_party/kasr` and `scripts/kact/kasr.py`. To inspect a built helper,
run it with `--check` or `--license`. For distribution include the exact
corresponding helper sources and build instructions alongside the release
and review the separately sourced model terms.

## Verification on macOS arm64

- `python3 scripts/build-desktop-host.py darwin-arm64` built the host and recognizer.
  Both `cargo build --locked --offline -p aster-desktop --features tauri/custom-protocol`
  shell builds passed in their respective product roots.
- In each product, `cargo test --offline -p aster-proto` passed 200 tests and
  regenerated the bindings. `cargo test --locked --offline -p aster-core --lib`
  passed 172 tests in Aster and 174 in ToWork. Clippy with
  `--locked --offline -p aster-core --all-targets --no-deps` completed with
  unrelated dead-code warnings for listed and sync_deepseek_archive.
- In each apps/web directory, `node_modules/.bin/tsc --noEmit`,
  `node_modules/.bin/vite build` and `node_modules/.bin/vitest run --maxWorkers=3`
  passed. Aster passed 266 tests and ToWork 255. pnpm rejected two packages
  under its minimum release age policy. The builds used already installed
  dependencies with identical package manifests and lockfiles. Temporary
  links used by ToWork were removed after the checks.
- `just desktop-shared-check` checked 95 shared sources and both identities.
  `python3 scripts/kact/test_desktop_rpc_matrix.py` passed four tests.
- Set `KASR_PUBLIC_WAV` to the public FunASR Mandarin fixture and
  `ASTER_DESKTOP_PRODUCT` to Aster or ToWork, then run
  `python3 scripts/kact/desktop_host.py smoke` with Python 3.11+.
  Both hosts passed the speech checks including silence, invalid audio and
  exact Mandarin text. The full suite intermittently timed out at the
  unrelated fs.find RPC. Both full runs passed with a temporary 30 second
  socket timeout for request 12. The repository's search timeout is unchanged.
- In temporary macOS bundle layouts, both hosts ignored old model and
  unreachable endpoint settings, rejected retired methods and settings,
  and returned the expected transcript with no WAV in the state directory.
  Also tested the same utterance padded to 25 seconds. It took 2888 ms
  in Aster and 2868 ms in ToWork. This checks segment transport, not
  sustained speech throughput.
- Cross-built Windows x64 and Linux x64 helpers. The latter produced
  the exact expected transcript in an offline Debian bookworm container.
  The cross-builds preceded the addition of the license display flag.

## Cleanup checks

Both local client configurations were checked after removing their obsolete
voice section. The remaining values and private file permissions were preserved.
No legacy model directories were found in either client data tree. There is no
runtime migration or fallback. Retired RPC names are used in rejection tests.
The standalone KAsr desktop build rejected an external model argument and a
build with an incorrect weight digest left the verified binary unchanged.
All 23 KAsr unit tests, the Mandarin end-to-end test and the desktop audio
boundary checks passed.

## Desktop input checks on macOS arm64

Temporary Aster Dev and ToWork bundles used fresh state, the debug shells,
built web assets and the bundled Desktop Host and KAsr executables.
With the MacBook Air built-in microphone as default input, both composers
started recording, counted time, stopped and reported silence. Neither
inserted text from the silent capture.

For a separate deterministic check, macOS Tingting synthesized
“今天天气很好，我们正在测试语音输入。” at rate 185. Only in the temporary
bundles, the recorder worklet replaced incoming samples with the fixture
timed to the input callback. Both hosts launched their own kasr-desktop.
Both editable drafts contained “今天天气很好。我们正在测试语音输入。”
The words matched and punctuation differed. Nothing was sent. No WAV
appeared in either state directory. The temporary bundles were removed.

## Isolated main branch verification

Exported only the staged speech changes over the main branch to exclude
other ongoing work in the development checkout. The embedded recognizer
source corresponds to kense-labs/kasr 3a0957a. Desktop 2bd6b84 passed 169
core tests and ToWork 9859a150 passed 173. Both TypeScript checks passed.
The K host and helper built on macOS arm64. All 95 shared sources matched
and the four RPC matrix tests passed. Under parallel build load one smoke
run timed out on file search and another on startup. Both products passed
on rerun with the default startup deadline and a temporary 45 second
deadline for request 12 only.

## Explicitly not claimed

No acoustic speech through the microphone, Windows runtime, other architectures,
signed installers, upgrade installation or publication was tested.
The Aster formatting check reports an existing difference in aster-core/build.rs.
The generated Settings.ts and StorageStatus.ts in both clients contain
ts-rs trailing spaces. Handwritten changes passed the whitespace check.
