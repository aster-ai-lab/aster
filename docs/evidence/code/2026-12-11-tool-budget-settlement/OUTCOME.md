# Tool-budget settlement across Core, ACP, and TUI

## Observed behavior and change

Four previously failing Core filters reproduced against the prior unit
executable. After the scheduler withdrew tool definitions at a positive
tool-round cap, the model could still return a tool invocation. The Core
completion adapter sent that response through the generic text-only repair
path. A repeated invocation produced a provider protocol defect, and a
successful repair could complete the turn without recording that the model
had attempted to exceed the tool allowance.

The scheduler now passes a typed completion mode when its presentation cap
and execution allowance are both exhausted. The mode reaches Core through
the projected completion, question cap, and usage wrappers. A recognized
attempt reaches the existing budget-denial transition with its identity and
without its arguments, accompanying prose, or permission prompts. A normal
closing answer still settles normally. Text-only requests from other causes
retain the ordinary repair path. The budget fact and ACP stop reason retain
their existing wire names.

Two recovery fixtures had stopped exercising their intended boundary. The
checkpoint cutover test now admits the read explicitly and requires a real
checkpoint export before simulating the generation change. The missing
receipt test now exercises a non-replayable verifier. It checks the actual
preparation policy before cutting the log, then verifies that the observer
neither repeats the invocation nor appends a settlement.

The automatic-delegation check now drives an owned Session and a real child
write tool. The earlier fixture wrote from the simulated provider itself,
outside the child's tool receipts. The replacement requires the requested
file bytes, the parent task receipt with the child's attributed change, and
the contract-enforced completion failure.

## Runtime verification

The local platform is Darwin arm64, macOS 27.2, with pinned Rust 1.97.1 and the
Studio submodule initialized at its recorded commit. Model endpoints for
the runtime checks are hermetic loopback fixtures.

| Command or artifact | Observed result |
| --- | --- |
| Prior Core unit executable with `explicit_positive_tool_count_still_refuses_the_next_call budget_denial_names_the_forced_stop failed_read_calls_still_exhaust_the_total_tool_budget task_child_run_step_budget_enforced --test-threads=1` | 4 failed |
| `cargo test --locked -p aster-effect --test tool_round_cap --test unbounded_counts --test harness` | 26 passed across three suites |
| `cargo test --locked -p aster-effect` | 191 passed, 1 ignored |
| `RUST_MIN_STACK=8388608 cargo test --locked -p aster-core --lib -- agent_api::tests::fact_log::no_count_limit budget_denial_names_the_forced_stop failed_read_calls_still_exhaust_the_total_tool_budget task_child_run_step_budget_enforced fact_run_without_permission_or_confirmation_presents_no_tools cutover_after_exact_preparation_cannot_change_the_pinned_recovery_generation combined_unknown_receipt_stays_unknown_without_effect --test-threads=3` | 12 passed |
| `RUST_MIN_STACK=8388608 cargo test --locked -p aster-core --lib agent_api::tests::subagent::auto_delegation_mutation_is_not_a_parent_narrative_success -- --exact` | 1 passed |
| Final Core unit executable from `crates/code/core` with `RUST_MIN_STACK=8388608` and `--test-threads=3` | 6,206 passed, 4 failed, 35 ignored in 1,566.72 seconds |
| Same executable, with the four failed filters and `--test-threads=1` after the full run exited | 4 passed in 17.44 seconds |
| Same executable with the CI ownership and consent filters `agent_api::goal_facade::tests fact_control:: goal_control:: hitl:: tool_confirmation:: --test-threads=4` | 534 passed in 72.58 seconds |
| `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp` | Passed |
| `cargo test --locked -p aster-acp --test acp_conformance_stdio --test boundary_e2e --test goal_resilience_e2e -- --test-threads=3` | 31 passed across three suites |
| `shipped_tui_e2e` with the queue, two resume, and tool-budget filters at `--test-threads=1` | 4 passed in 20.57 seconds |
| `cargo test --locked -p aster-acp --test shipped_tui_e2e --test tui_913_hermetic -- --test-threads=2` | 60 shipped and 13 portable tests passed, 2 ignored |
| `shipped_tui_e2e --ignored --exact goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal --test-threads=1` | 1 passed in 128.79 seconds |
| `cargo clippy --locked -p aster-effect -p aster-core -p aster-acp --all-targets --no-deps` and the ACP-only repeat after fixture changes | Passed with warnings |
| `cargo check --locked -p aster -p aster-acp -p aster-core -p aster-effect --all-targets` | Passed with warnings |
| `cargo check --locked -p aster-core --features ci-all,deep-live` | Passed with warnings |
| `cargo fmt --all -- --check`, `git diff --check`, and `rustfmt --edition 2024 --check verification/git_scope.rs verification/acp_frame_limit.rs` | Passed |

The packaged-runtime test inputs are copies of both binaries from this
checkout. Each copy reported the same build ID through `--build-id`.

```text
aster-cli-pair-v1:04b654e2327db473b054a3350cd514e2c40b1a1c:aarch64-apple-darwin
```

The new PTY test reads one fixture file, receives a late write from the
loopback provider and sees the typed budget notice in Fullscreen mode. The
test reads the durable fact format using `aster-effect`'s parser, requires
one read result and one budget denial, checks that the write target does not
exist, and successfully submits a follow-up. The ACP conformance executable
uses its Cargo-built companion. The PTY executables use the immutable pair.

The first concurrent TUI run exposed fixture timing assumptions. The queue
case now waits for the initial request at the provider before adding prompts.
The resume cases wait for the actual result row in either fold state and
require the restored assistant response and session ID. The command tour
waits for the welcome frame after deletion before asking for session info.

All seven distinct failures remaining in the [previous Core outcome](../2026-12-11-core-workspace-observation/OUTCOME.md)
passed their targeted checks. The new full run still encountered the
five-second fixture deadline in four bounded-update cases. Those cases drive
unlimited tool rounds, so the scheduler uses standard completion mode. All
four passed once the large workspace fixture and the full Core suite had
finished. They also passed in the four-thread CI subset. The five-second
deadlines and the expected counts stayed fixed.

## Linux ARM64 PTY verification

Rust 1.97.1 and Zig 0.17.1 built both executables and test binaries from
this checkout for `aarch64-unknown-linux-musl`. The initial link failed
because the host archiver left empty jemalloc archives. The isolated build
path provided target-prefixed LLVM `ar`, `ranlib`, and `nm`. The same
Cargo build then passed with the Linux CLI release feature set and the debug
profile. Both executables are statically linked AArch64 ELF binaries.

```sh
cargo build --locked --target aarch64-unknown-linux-musl --jobs 4 \
  -p aster -p aster-acp --no-default-features \
  --features aster/jemalloc,aster/confine-noop,aster-acp/svg-png,aster-acp/account-import \
  --bin aster --bin aster-acp --test shipped_tui_e2e --test tui_913_hermetic
```

Docker Engine 29.8.2 ran the tested pair on a Linux AArch64 kernel. The
container used a read-only bind mount of the build output and
`--network none`. The two binaries reported the same build ID.

```text
aster-cli-pair-v1:877c67d78dc95f524a34002a0cf466d8f960c66f:aarch64-unknown-linux-musl
```

The Debian Bookworm test image supplied Python 3.12, `procps`, and
`bubblewrap`. The first image lacked `/bin/kill`, causing the foreground
editor test to fail before it could send SIGTERM. The portable suite then
exposed the missing Bash sandbox dependency. Docker's default namespace
restrictions also prevented Bubblewrap from mounting its own procfs. The
final ephemeral container used `--user 65534:65534 --cap-drop ALL` with
`--security-opt seccomp=unconfined --security-opt systempaths=unconfined`
for Bubblewrap's nested namespaces. The product kept its native sandbox.
The fixture commands and assertions stayed unchanged.

| Command through the Linux PTY harness | Observed result |
| --- | --- |
| `tui_913_hermetic --test-threads=2` | 13 passed in 7.98 seconds |
| `shipped_tui_e2e --test-threads=2 terminal_lifecycle session_controls::resume session_controls::queue` | 14 passed in 28.14 seconds, 48 outside the filter |

The Linux cases exercised scrollback in both layouts, resize with a draft,
the session restore retry, transcript export, the editor handoff and
the tool-budget notice. They also exercised both shell-based fixture repair
flows with Bash through Bubblewrap.
[History recovery and its regression oracles](../2026-12-11-tui-history-recovery/OUTCOME.md)

## Formal model

The model anchors to `c678c052fd9ca13c8b00e5214a8fd3a7d951b541` and models
the working-tree changes at the scheduler and adapter anchors. It covers
one inference from a bounded execution count, including independent limits,
tool visibility, a generic retry, cancellation, and denial. The properties
were frozen without a separate human review.
[CoreToolBudgetClosing.tla](../../../../specs/tla/CoreToolBudgetClosing.tla)

The `model-check-design` runner from [dmoka/skills](https://github.com/dmoka/skills)
at `d1006e14b02b3aa8ea2c4e7532eeeb6db1b41ede` returned `PASS` at bounds 2 and 3
with 746 and 1,550 distinct states respectively. Both searches reached every
action, exhausted the queue and kept deadlock checking enabled. Anchor and
freeze checks passed with zero escape hatches.

After the final macOS PTY suites and again after the Linux PTY suites, both
bounds passed for this model and for `CoreSessionAdmission`,
`AcpLoadPublication`, `TuiResumeRetry`, and `TuiSidecarBackpressure`.
Each campaign ran 10 searches and each search finished with an empty queue.
After both platforms passed, Kani also rechecked the ACP frame arithmetic
with 5/5 covers and the bounded Git worktree predicate with 3/3 covers.

| Invariant | Mutation caught | Runtime counterpart |
| --- | --- | --- |
| `ClosingHasBudgetAuthority` | Classify any withdrawn presentation as budget exhaustion | The Effect test supplies a reached display cap with four execution slots available and expects the standard completion mode. |
| `ClosingToolBypassesRepair` | Route all unavailable calls to the generic repair | The four pre-change Core failures replay this path, including a repeated invocation and a repair that loses the stop reason. |
| `PreparationRequiresAllowance` | Admit an invocation with an exhausted allowance | The confirming Effect fixture asserts no preparation, and the PTY test checks that the late write leaves no receipt or file. |

Replay with `anchors.sh specs/tla/CoreToolBudgetClosing.tla --repo "$PWD"`,
`freeze.sh check specs/tla/CoreToolBudgetClosing.tla`, and
`model-check-design.sh specs/tla/CoreToolBudgetClosing.tla --workers 1` from
the pinned skill scripts. The larger config changes `Bound` to 3. Run
`able-to-fail.sh` on the corresponding guard for each negative case.

## Explicitly not claimed

- The model abstracts the provider transport, system clock, tool runner,
  and persistence implementation. Runtime tests supply evidence for those
  paths where exercised.
- Full-workspace validation on this host previously stopped in Capture. The
  installed Command Line Tools still lack the full Xcode toolchain.
- The Core full-run row records its four timing failures even though the same
  executable subsequently passed the failed cases in isolation.
- Linux verification used a debug build and the selected shipped PTY cases.
  The native Windows release PTY job and the live provider case have no
  observed run in this checkout.
