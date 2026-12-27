# Preserve non-ANSI ACP command-line arguments

[Windows transport job 161238060579](https://github.com/aster-ai-lab/aster/actions/runs/52143620225/job/161238060579) built the executable but printed "Invalid ACP working directory" before initialize. The existing replay runs in a directory with spaces and Chinese characters and passes its absolute path via --cwd. The pinned K 0.9.3 runtime converts narrow main argv from CP_ACP after the CRT can already have substituted unrepresentable characters.

The ACP entry point now reads one argument vector. On Windows the product adapter uses GetCommandLineW and CommandLineToArgvW and the existing UTF-16 decoder. On POSIX it uses the K OS argument list. No change to the replay input, timeout, directory validation, or runner configuration.

## Checks

- On macOS arm64, used the pinned K 0.9.3 compiler and isolated sources from e8e2a1631. Ran k check apps/aster-acp/main.k --offline on the host and after candidate.select_modules for linux-x64 and win32-x64. Three checks passed.
- Built the host ACP with k build apps/aster-acp/main.k --offline and ran replay.probe against it. One local mock-provider session passed. The win32-x64 cross.compile_for build using Zig 0.17.1 linked successfully.
- Recreated the change on upstream addee13e6 without the overlapping F2 work. Regenerated k/k.lock with k lock --offline and verified k lock --locked --offline. Only the aster_os digest and checksum changed.

## Explicitly not claimed

Cross-compilation does not establish Windows execution. The Windows Actions job is the runtime gate. No GUI or external model was used.
