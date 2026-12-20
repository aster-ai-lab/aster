# Core routing and compaction

Local validation on macOS arm64, Rust 1.97.1, default package features.
The checkout contains other uncommitted changes.

## Issue 391

- The request to transcribe audio followed by a Host execution protocol
  containing test -f caused fact_auto_delegation_args to emit a task
  before any workspace changes. The focused test failed on that exact
  request before the fix.
- The first model request now checks whether replay restored mutations.
  The automatic candidate list omits verification on an empty ledger.
  Explicit naming still works. The standalone Host execution protocol
  header with or without a colon ends the routing input. The delegated
  prompt retains the original constraints.
- cargo test --locked -p aster-core --lib auto_delegation --
  --test-threads=1 passed 20 tests, including the new regression and
  the explicit and pending-work cases.

## Explicitly not claimed

There is no shell isolation for manually requested verification or
pending-work delegates. Other host framing conventions, a live provider,
cross-platform execution and release are unverified.

## Issue 392

The issue reports repeated edits to a verification report after the
gate instructed the model to bind verification_report.effect_digest.
The guidance now identifies the host as the binder, prohibits writing
the digest to the workspace and directs stalled checks to report missing
evidence. Required evidence, host waivers and file tracking are unchanged.

The Core continuation for an open external observation carries the turn,
observation digests and local count in CompletionGateContinued. ACP
forwards it as completion_gate_continued. A host admission retry of an
unverified mutation instead emits host_gate_bound after recording the
host report. The unattended result counts each type independently.
Preview hints alone do not imply a continuation.

- cargo test --locked -p aster-acp --lib unattended -- --test-threads=1
  passed 44 tests.
- cargo test --locked -p aster-core --test event_protocol_v1 passed
  10 tests after the event was registered in the protocol table.
- cargo test --locked -p aster-acp --test unattended_e2e
  unattended_prompt_binds_proves_and_records_without_touching_the_workspace
  passed 1 test. A real process used a local provider and emitted host
  bind updates with consecutive counts and nonempty digests. The record
  matched the updates and counted zero Core continuations.
- cargo clippy --locked -p aster-core -p aster-acp --all-targets
  --no-deps passed with existing warnings. The two long signatures
  reported in agent/turn.rs are outside the new event arm.

## Issue 393

The initial synthetic receipt fixture omitted the originating model
call and failed schema validation. After recording the call and result
in order, the assertion found zero copies of the modified path before
the fix. SessionCompact now projects the first before identity and
last after identity in receipt order, including failed writes. It uses
the existing public compaction source for an over-budget list where
available. A missing first observation remains unknown.

- cargo test --locked -p aster-core --lib -- compaction auto_delegation
  mutation_feedback_gives --test-threads=1 passed 123 tests, one ignored.
  The new two-compaction test used a non-Git temporary directory, two
  different writes, a non-ASCII path containing a space, and compared
  both observed SHA-256 values after each compaction.
- From this directory, Temurin 21 java -XX:+UseParallelGC -Xmx512m
  -cp "$jar" tlc2.TLC -workers 1 -metadir "$out" -config
  ReceiptHistory.cfg ReceiptHistory.tla with tla2tools 1.7.4 generated
  127,860 states. All 54,849 distinct states satisfied History. The
  model compares replay against independent first/latest tracking
  across two paths, up to three receipts and two compactions.
- cargo fmt --all -- --check and cargo check --locked --workspace
  --all-targets passed before the additional effect change below.

## Repeated short replies

Running target/debug/deps/aster_core-5a3b33d10fb807f3 --ignored --exact
agent::conversation_compaction_soak::soak_compaction_drops_expired_secrets
failed at session creation. The unchanged fixture declares 4,000 tokens
below the 12,288 minimum. A separate diagnostic at 12,288 with the
fixture's fixed eight-token usage returned 200 messages without a
summary call. Fresh usage outranks the character estimate as required
by fresh_reported_usage_keeps_priority_over_the_character_estimate.
A second diagnostic used the ASCII length estimate for usage only,
retaining all 100 inputs and assertions. Before the effect change it
made 96 summary calls but retained 105 rows including 96 old replies
without the associated user turns. The focused compact_tail test
failed before the fix. Only public text immediately before a tool
record is now eligible for extra retention beyond the contiguous tail.
The compiled aster-effect library test executable with compact_tail
--test-threads=1 passed 7 tests.

## Explicitly not claimed

No backup extension is treated as proof that an edit is disposable.
The caller may still produce repeated backup files. The external
observation continuation was exercised by wire and accounting tests,
not a live external observer. File identities cannot recover original
bytes. The model does not prove artifact availability or arbitrary
transcript sizes. The diagnostic is separate from the ignored fixture.

## Final effect verification and retention limit

- cargo test --locked -p aster-effect --lib -- --test-threads=1
  passed 120 tests, including the new regression, in 367.59 s. The
  ignored child process probe is invoked by its parent test.
- cargo build --locked -p aster-core --lib, cargo clippy --locked
  -p aster-effect --all-targets --no-deps, cargo fmt --all -- --check,
  cargo check --locked --workspace --all-targets and git diff --check
  passed. Existing unrelated warnings remain.
- A separate rustc --edition=2021 --test diagnostic against the rebuilt
  Core library at the 12,288 host floor, with the same 100 prompts and
  the ASCII estimate for reported usage, made 96 summary calls. The
  live history fell from 105 rows to 10 and no longer carried the early
  marker. The file store had zero bytes without explicit save, so its
  empty scan is excluded from evidence.
- With session.save().await before the scan, the old assertion failed.
  The store contained 11,104,100 bytes. Reopening the synthetic JSON
  located the marker only in artifacts, not session or run_records.
  The two recover_public tests passed in the Core selection above.
  lossy_manual_compaction_retains_exact_public_source_for_existing_read
  requires an earlier transcript artifact to survive save and resume.
  This diagnostic does not prove whole-store erasure. No transcript
  artifact was removed and the ignored fixture was not modified.

## Issue 391 — native unattended protocol regression

macOS arm64, Rust 1.97.1, locked ACP default features. Run the ACP
binary against a local model in an empty non-Git directory. The request
asks for audio transcription and appends a Host execution protocol
containing test -f score.musicxml. The first diagnostic assumed one
generation and failed. A trace showed 16 parent requests. The text-only
fixture returned "ok", consuming the host idle budget. Every request
carried the parent task tool. The final regression checks the capability
of every matching tool-enabled request and requires at least one.
It also requires a completed turn, no tool results, zero successful
tool calls, zero host binds, zero external continuations and no files.

- cargo test --locked -p aster-acp --test unattended_e2e --
  turn_zero_host_checks unattended_prompt_binds --test-threads=1
  passed two tests. The resulting unattended_e2e-525079aa03c3682c
  executable with --test-threads=1 passed all 36 cases in 89.44 s.
- Temurin 21 java -cp tla2tools-1.7.4.jar tlc2.TLC -workers 1 -config
  InitialRouting.cfg InitialRouting.tla generated 1,280 states. All
  256 distinct states satisfied Safe. This abstracts one verifier,
  enabled and manual routing, explicit requests, replayed pending work
  and a separate protocol suffix.
- cargo clippy --locked -p aster-acp --all-targets --no-deps passed
  with existing warnings. No new diagnostic identified on the new test.
  cargo fmt --all -- --check and git diff --check passed after removing
  temporary request tracing. The system Python lacks tomllib. Using
  the installed Python 3.12.16, python3 tests/workspace_dependencies.py
  passed eight tests and python3 tests/code_release_workflow.py passed seven.

### Explicitly not claimed

The mock does not transcribe audio. The test isolates pre-inference
routing and does not treat a model retry as a gate continuation.
The model assumes typed routing categories and a recognized protocol
boundary. It does not prove natural language classification, the
permission system, arbitrary child commands or cross-platform behavior.

## Combined verification

cargo check --locked --workspace --all-targets passed in 41.22 s
with existing warnings including future compatibility notices for
block 0.1.6 and proc-macro-error2 2.0.1.

## R162 Closure · #391 mutating-bash denial, #392 byproduct filter + gate-bind cap, #393 read-only baseline recovery

Local validation on macOS arm64, Rust `1.97.1`, `CARGO_INCREMENTAL=0`, paired
versions `aster` `0.5.19` and `aster-core`/`aster-acp` `9.4.16`.

### Changes verified

- **#391**:
  - `crates/code/core/src/agent/auto_delegation.rs`: `routing_request()` now
    strips unattended `Host note: A host admission bind...` framing in addition
    to `Host execution protocol`, preventing unattended host notes from
    nominating `verification` subagents.
  - `crates/code/core/src/permissions/policy.rs` &
    `crates/code/core/src/permissions/style_specialty.rs`: added
    `DENY_MUTATING_BASH_RULE = "Bash(@mutating)"` checked against
    `shell::analyze(command).writes_files()` in `PermissionPolicy::check_bash`
    (preserving `PermissionPolicy` public struct layout and wire format) and
    enabled it on `verification_permissions()` (`AgentStyle::Verification` and
    `AgentStyle::CodeReview`), allowing read-only verification commands while
    denying mutating bash (`>`, `>>`, `rm`, `mv`, `cp`, `sed -i`, `touch`,
    `mkdir`, `git checkout`, `tee`).
- **#392**:
  - `crates/code/core/src/porcelain.rs`: added `is_tool_byproduct_name()` in
    both `is_harness_path` and non-Git file indexing to ignore unambiguous tool
    side effects (`*.FCBak`, `*.FCBak<digits>`, `*.pyc`, `*.pyo`, `.DS_Store`,
    `.*.swp`, `.*.swo`, `*~`) while preserving user `*.bak` files and CAD
    deliverables (`*.FCStd`).
  - `crates/code/acp/src/unattended.rs` & `agent/unattended_turn.rs`: added
    `LOOP_POLICY.host_max_gate_binds = 8` and
    `HostAdmissionStep::GateBindBudgetExhausted` (fail-closed on the 9th
    distinct digest), plus escalated anti-spin guidance in `bind_continuation`
    when `bind_count >= 2`.
- **#393**:
  - `crates/code/core/src/baseline_snapshot.rs`,
    `tools/builtin/{write.rs,edit.rs}`, `fact_control/compaction.rs`: captures
    an immutable first-edit read-only copy (`<= 512 KiB`, max `64`/session,
    atomic `create_new(true)`, mode `0o444` on Unix, skipping symlinks and Git
    repos) under `<workspace_state_dir>/baselines/<session>/<sha256>` and
    projects `"baseline_file"` into `## Session file changes` on every
    compaction so original bytes survive arbitrary compactions in non-Git
    workspaces without scraping session logs.

### Actual test & formal verification counts

- `cargo test --locked -p aster-core --lib baseline_snapshot`: 4 passed, 0 failed.
- `cargo test --locked -p aster-core --lib auto_delegation`: 20 passed, 0 failed.
- `cargo test --locked -p aster-core --lib style_specialty`: 5 passed, 0 failed.
- `cargo test --locked -p aster-core --lib porcelain::receipt_tests`: 43 passed, 0 failed.
- `repeated_compaction_retains_first_observed_identity_without_git`: 1 passed, 0 failed (verifies both SHA-256 identity and readable original bytes at `baseline_file` across repeated compactions).
- `mutation_feedback_gives_a_literal_path_check_without_granting_verification`: 1 passed, 0 failed.
- `cargo test --locked -p aster-core --test event_protocol_v1`: 10 passed, 0 failed.
- `cargo test --locked -p aster-effect --lib compact_tail`: 7 passed, 0 failed.
- `cargo test --locked -p aster-acp --lib unattended::tests -- --test-threads=1`: 15 passed, 0 failed.
- `cargo test --locked -p aster-acp --test unattended_e2e -- --test-threads=1`: 36 passed, 0 failed (75.24s).
- TLC 1.7.4 (`Temurin 21`):
  - `InitialRouting.tla`: 1,280 states generated, 256 distinct states, 0 errors.
  - `ReceiptHistory.tla`: 127,860 states generated, 54,849 distinct states, 0 errors.
  - `HostGateBudget.tla`: 16,981 states generated, 3,631 distinct states, depth 14, all safety invariants + temporal liveness `EventuallyTerminates` satisfied, 0 errors.
- `cargo clippy --locked -p aster-pager -p aster-core -p aster-acp -p aster-effect --all-targets --no-deps`: passed (0 new diagnostics on modified lines).
- `cargo check --locked --workspace --all-targets`: passed.
- Python gates (Python `3.13.18` + Rust `1.97.1`): `release_governance.py` 20/20, `cli_release_workflow.py` 24/24, `code_release_workflow.py` 7/7, `workspace_dependencies.py` 8/8, `line_endings.py` 6/6.

### Explicitly not claimed

- `baseline_snapshot` intentionally skips files larger than `512 KiB`, symlinks,
  entries beyond `64` files per session, and mutations made outside `write`/`edit`
  (such as arbitrary `bash` commands); those still retain SHA-256 pre-image
  identities in `## Session file changes` without byte snapshots.
- `Bash(@mutating)` enforces static shell-parser mutation detection
  (`shell::analyze(command).writes_files()`) rather than an OS-level sandbox;
  an arbitrary script invoked through an interpreter without redirects is not
  blocked by OS isolation.
- Cross-platform Windows/Linux native execution and live third-party LLM runs
  are delegated to GitHub Actions qualification workflows rather than claimed
  from this macOS arm64 host run.
