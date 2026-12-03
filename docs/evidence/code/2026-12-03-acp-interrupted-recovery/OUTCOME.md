# ACP interruption recovery

The reported session used CLI 0.4.10 and ACP 9.3.9, with matching installed build IDs. Its final Bash call started an SSH file-name enumeration. The ledger has a `NeverReplay` preparation and no terminal receipt bound to the invocation. A replacement ACP appeared about 42 seconds later. Three later write-capable calls were denied. The original session history remains on disk. [Observed receipt](observed-incident.log)

The Pager reproduction withheld a heartbeat response. The old supervisor killed the first sidecar before its EOF handler could retain a cleanup receipt. The replacement detected the missing receipt and the test failed. The updated supervisor drops the transport, then gives the original process up to eight seconds to finish. The replacement starts after the original has exited or been reaped. All 11 transport tests passed, including a child that handled EOF and one that ignored it. [Before](transport-before.log) · [After](transport-after.log)

A separate real ACP probe closed stdin while a local command was active. ACP exited 0 in 131 ms and wrote a `cancelled` receipt bound to the same preparation, with complete observations for the one written file. The command's last write never happened. Cold load of the same session made zero model requests. A subsequent prompt appended `continued` exactly once. [Native ACP receipt](native-acp-eof.json)

When the original outcome still needs review, `/recover` opens a new session in the same workspace with an editable read-only review draft. The draft names the original session and waits for explicit submission. The original ledger retains its unconfirmed effect. Five focused tests covered the live and cold-restore notices, the three terminal display modes, inherited permission settings, a busy source and an empty source.

The exact `2e578bf98703` native pair passed a fullscreen PTY watchdog replay with the real ACP and a loopback model. The fixture withheld one heartbeat; the old ACP received EOF, returned a complete cancellation receipt, and exited before the replacement loaded the session. The first write and the follow-up write each happened once. The interrupted command's last write never occurred. [Paired identity](pair-identity.log) · [Watchdog receipt](native-watchdog.json)

A separate native PTY loaded an unresolved Goal with a previously denied write. `/recover` opened a different session in the same workspace, rendered its unsent draft, and started no model requests. The original fact bytes and first tool's write were preserved. [Cold frame](recovery-source-frame.txt) · [Draft frame](recovery-draft-frame.txt) · [Recovery receipt](recovery-draft.json)

Actual macOS Terminal used FiraCode-Regular at 96×28 during execution and 68×18 after resize. The generated title and suggestion were visible at the recorded sizes. [Terminal receipt](fira/terminal.log) · [Running title](fira/running-title.png) · [Settled narrow](fira/settled-narrow.png)

The first full Pager library run exposed two command registry omissions. `/recover` now appears in the Aster effective command list and is reserved in the shell so a skill cannot shadow it. The original run stopped at 10,473 passed, two failed and four ignored before the other libraries ran. [Registry failure summary](command-registry-before.log)

The rebuilt `522ae9c01f7f` pair repeated both native recovery paths, plus three FiraCode-Regular captures. Fullscreen, Inline, and Minimal each opened the unsent recovery draft. Inline and Minimal kept the draft over 96×28 → 68×18 → 96×28 in real PTYs, with no model calls or changes to the source ledger. [Pair identity](verified-522ae9/paired-identity.log) · [Watchdog](verified-522ae9/native-watchdog.json) · [Fullscreen](verified-522ae9/recovery-draft.json) · [Inline](verified-522ae9/recovery-inline.json) · [Minimal](verified-522ae9/recovery-minimal.json) · [Fira Code](verified-522ae9/fira/settled-narrow.png)

Six terminal libraries passed 12,280 tests with four existing ignores. The real shipped PTY suite passed 48 with two existing ignores. Default-feature Clippy for Pager and Shell passed with existing warnings, and 105 release and workspace policy checks passed. The separate optional `local-workspace` Clippy attempt failed in unchanged Shell gateway code. [Registry checks](verified-522ae9/command-registry-after.log) · [Final counts](verified-522ae9/local-checks.log)

```sh
export TMPDIR=/Volumes/GXF-Q-8T/.aster-tui-tmp
export CARGO_TARGET_DIR=/Volumes/GXF-Q-8T/aster/target/tui-verify-20261203
export CARGO_PROFILE_DEV_DEBUG=0 CARGO_PROFILE_TEST_DEBUG=0 CARGO_BUILD_JOBS=7 RUST_MIN_STACK=8388608
cargo test --locked -p aster-pager --lib acp::aster_spawn::transport_tests::supervised_sidecar_retires_child_before_replacement -- --exact --nocapture
cargo test --locked -p aster-pager --lib acp::aster_spawn::transport_tests -- --test-threads=1
cargo test --locked -p aster-pager --lib unresolved_effect_recovery -- --test-threads=1
```

## Explicitly not claimed

The original sidecar's exit cause and the remote command's completion could not be established. The original receipt was left open. The retirement and real ACP probes exercised macOS ARM64 and Rust 1.97.1. A force-killed process or a remote host that supplies no verifiable result may still require review.
