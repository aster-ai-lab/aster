# ACP unattended resilience, issues #404 and #405

Verified on macOS arm64 with Rust 1.97.1, default package features unless indicated, initialized Studio and `export RUST_MIN_STACK=16777216`. Commands ran from the repository root in the existing shared checkout.

## Reproduction and changes

- #404 reproduced as JSON-RPC -32603 when admission converted a lost log ownership error to a string. Preserve the source and check the overridden state directory before continuing after an attempt. The stdio regression verifies one gateway request, a failed `_aster/turn/outcome` under `params.outcome`, -32042 and a persisted failed result with terminalEvent, exitCode 1 and lastError. The cleanup case removes a matching fixture in the child’s private TMPDIR and checks that the host state survives. No global /tmp cleanup ran.
- The old path replacement test expected a successful append after a symlink swap. It now requires typed read and append failures and verifies unchanged data at both locations.
- #405 quarantines malformed names before durable preparation. Tests cover streaming with and without DONE, non-streaming, paired parent and delegate results, strict prepared facts, and recovery through a later valid tool. The request log guard leaves scope before async shutdown. Both runs completed after the scope change.

## Verification

| Command | Result |
| --- | --- |
| `cargo test --locked -p aster-core --test malformed_tool_name_recovery` | 2 passed |
| `cargo test --locked -p aster-acp --test unattended_resilience_e2e` | 3 passed with the real unattended binary and a loopback model server |
| `cargo test --locked -p aster-core --lib -- state_root::tests event_protocol::tests llm::sanitize::tests` | 17 passed (5, 8, 4) |
| `cargo test --locked -p aster-core --test state_root_override --test event_protocol_v1` | 1 and 10 passed |
| `cargo test --locked -p aster-acp --lib unattended::` | 41 passed |
| `cargo clippy --locked -p aster-effect -p aster-core -p aster-acp --all-targets --no-deps` | Completed. Existing diagnostics include unused code, argument counts and web_search unused mut. No primary warning location on a changed line. |
| `cargo fmt --all -- --check` | Exit 1 on unrelated local changes in crates/code/core/src/tools/builtin/web_search.rs and web_search/tests.rs only |
| `rustfmt --check --edition 2021 --config skip_children=true <35 affected Rust files>` | Passed |
| `cargo test --locked -p aster-effect` | 121 unit and 76 integration passed. One child probe ignored by default and invoked by its parent test. |
| `cargo check --locked --workspace --all-targets` | Passed with warnings including future incompatibility notices for block and proc-macro-error2 |
| `cargo check --locked -p aster-core --features ci-all,deep-live` | Passed with warnings |

Final runs total 271 passed, 0 failed, 1 ignored. The first Effect run was stopped after the replacement assertion failed and superseded by the complete rerun. The first ACP rerun after fixing admission exposed an incorrect test assumption about ACP extension encoding. The final assertions check the actual stdio envelope.

## Bounded model checking

The supplied Java 21 executable was absent. OpenJDK 11.0.31 ran TLC 2.19 with the supplied JAR. JAVA_HOME below denotes that runtime.

```sh
cd specs/tla
for m in FactStoreLossTerminalSettlement MalformedToolNameQuarantine
do
  "$JAVA_HOME/bin/java" -cp ~/.cache/model-check-design/tla2tools-1.7.4.jar tlc2.TLC -workers 1 -metadir "/tmp/verify404405/$m-states" "$m"
done
```

| Model | Generated | Distinct | Depth | Errors | Liveness |
| --- | ---: | ---: | ---: | ---: | --- |
| FactStoreLossTerminalSettlement | 260 | 162 | 14 | 0 | EventuallySettled |
| MalformedToolNameQuarantine | 188 | 138 | 11 | 0 | EventuallyTerminates |

## Explicitly not claimed

No native Linux or Windows run, live provider campaign, full Core or ACP suite, clean checkout run or warning-free workspace. The cleanup test uses an isolated temporary directory. State placement avoids the cleanup glob and does not provide OS isolation from deliberate same-user deletion. TLC covers the configured finite models only.
