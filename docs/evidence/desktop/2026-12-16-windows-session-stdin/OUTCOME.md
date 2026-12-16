# Windows session creation with an open ACP input pipe

Windows 11 x64 build 22631 on 4090 and macOS 27.2 arm64 used Rust 1.97.1
in the checkout. Windows runs used isolated homes and a loopback streaming
provider. The desktop build was unchanged between runs. Only its ACP companion
changed. The installed application was left in place.

## Reproduction and change

- The original native send stayed pending across seven snapshots without
  reaching the provider. The browser run reported an ACP session/new timeout.
- In the Windows scratch directory, `python gitprobe.py` ran the same
  noninteractive rev-parse query with a pending reader on the input pipe.
  The shared-pipe case was still waiting at three seconds and returned when
  the writer closed. Null input returned in 0.172 seconds outside a repository.
- Both Git command builders now disconnect standard input. The ACP timeout
  and optional Git discovery behavior are unchanged.

## Windows builds and tests

Desktop checkout commands were `pnpm.cmd --dir apps/web build` and
`cargo build --locked -p aster-cli --all-features --bin aster-client -p aster-desktop --bin Aster`.
The root workspace command was `cargo build --locked --release -p aster-acp --bin aster-acp`.
The following local harnesses ran from `D:\tmp\aster376` on the test host.

`python probe.py minimal git fullpath fullnative` and
`python afterprobe.py minimal git fullpath fullnative` measured seconds from
process launch through session/new, including initialization. All four fixed
probes succeeded. The direct probe waits beyond the desktop timeout.

| Environment | Original | Fixed |
| --- | ---: | ---: |
| Minimal | 1.250 | 3.672 |
| Minimal plus Git | 31.203 | 4.219 |
| Full PATH | 32.235 | 6.234 |
| Full environment with restricted PATH | 31.250 | 6.218 |

- `python -u startui.py` and `python -u afterui.py` launched
  `native\Aster.exe --new-instance` and `fixed\Aster.exe --new-instance`.
  agent-desktop used UI Automation SetValue and Invoke with window screenshots.
  The window was foreground during testing. No physical pointer actions were
  used. Fixed native run 1/1 passed. The streaming request arrived at 2.828 s
  and the snapshot contained the reply at 5.109 s.
- `node after.cjs project`, `node after.cjs quick`, `node nogit.cjs nogit`
  passed 3/3 in headless Chrome with the Windows client and fixed ACP.
  Each sent two prompts, restarted the host, recovered the second reply,
  checked the composer was editable and counted exactly two streaming requests.
  The project path included spaces and Chinese characters. The no-Git process
  omitted Program Files search roots, had an empty local programs directory
  and verified that `where.exe git.exe` returned 1.

## Rust verification

- Windows `cargo test --release --locked -p aster-core --test git_read_queries`
  passed 2/2. macOS `cargo test --locked -p aster-core --test git_read_queries`
  passed 2/2. The new test keeps the protocol writer open while preparing a
  session and verifies the repository's local exclude file.
- On macOS `cargo fmt --all -- --check`,
  `cargo clippy --locked -p aster-core --all-targets --no-deps` and
  `cargo check --locked -p aster-core --features ci-all,deep-live` passed.
  Clippy reported warnings outside the two changed files.
- Default SDK 27.2 failed to load SwiftUIMacros in the capture helper.
  `SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk cargo check --locked --workspace --all-targets`
  passed with warnings, including future incompatibilities in block 0.1.6
  and proc-macro-error2 2.0.1.

## Explicitly not claimed

No production inference, physical Git uninstall, Linux execution, signed
installer, release or upgrade was tested here. Times are individual observations.
An independent synthetic test that discarded a WebSocket receipt while keeping
the connection open also left a pending send. This change does not address that
transport fault.
