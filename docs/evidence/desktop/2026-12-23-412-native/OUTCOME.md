# Native Aster fork boundaries for #412

Desktop enables this path only when Aster advertises both session loading and
`_meta["aster/sessionPrefixFork"]`. When Desktop opts into `aster/turnBoundary`,
ACP records the source cut under the prompt permit. A successful prompt can
supply a boundary only if the transcript ends with a single new completed
turn since that cut. Older completed markers are ineligible. If either
read fails, the reply still succeeds without a selectable cut. These two
opt-in transcript reads run off the async executor.

Replay uses the Core transcript notification's `entryId`. The same ID
identifies the live turn end. Message grouping keeps its existing IDs.
The adapter checks each page's operation, session, cut and cursor. Only a
unique completed marker is eligible. A whole fork through this extension
requires the latest entry to be complete. The fork request pins the
workspace and source cut, and the reply must identify the same parent,
child and boundary. No prompt is submitted to create the fork.

A live source is never reloaded by this operation. For an unattached
source the adapter follows the existing history reader's close policy
after attempting the fork. Hosts supporting `session/close` receive it.
Aster currently retains loaded sessions in that process until replacement
or shutdown. The new child is loaded separately for its own native history
and options.

## Verification

On macOS 27.2 arm64 the Desktop archive used stable Rust 1.99.1 with
`9bcf08b` plus the adapter changes. The parent ACP build used the repository
toolchain. The following commands ran in the Desktop archive.

- `cargo metadata --offline --format-version=1` updated the existing lockfile
  for the adapter's direct dependency on the already resolved UUID package.
- `cargo fmt --all -- --check` and
  `cargo clippy --locked -p aster-agent-acp --all-features --all-targets --no-deps`
  passed.
- `cargo test --locked -p aster-agent-acp --lib` passed 23 tests.
  `cargo test --locked -p aster-agent-acp --test fake_acp` initially caught
  replay messages starting a synthetic live turn during attach. After the
  fix the fake-agent suite passed, including pagination, changed cuts,
  duplicate, missing and nonterminal boundaries, incorrect lineage, whole
  fork, parent reuse and independent sends. The final compiled library
  and fake-agent executables passed again with the source close policy.

## Local ACP integration

The parent built `cargo build --locked -p aster-acp --bin aster-acp`.
The temporary Rust target used the actual Desktop adapter, ACP binary
and Core storage in a fresh workspace with a space and a Chinese character
in its name. The Python relay served deterministic replies on loopback.
While Cargo's build directory was busy, the corrected Rust probe was
first linked with rustc against the same Cargo-built adapter dependencies.
The subsequent Cargo-built probe passed independently with the same five requests.

The initial probe expected a new native completion marker for each
inherited turn. It saw zero on a child that had not yet run a prompt.
This matches the native child projection checked in
`crates/code/acp/src/agent/host_methods_tests.rs` by
`prefix_fork_preserves_source_and_returns_only_the_verified_child_prefix`.
The corrected probe checks exact inherited questions and assistant replies,
and still verifies the original parent's three completion markers and the
stability of both earlier marker IDs across reloads.

One integration test passed. The relay observed five model requests.
The table lists the user-message markers present in each request.

| Request | Markers |
| --- | --- |
| First parent turn | first-001 |
| Second parent turn | first-001, second-002 |
| First continuation on branch B | first-001, third-003-branch |
| First continuation on branch A | first-001, third-003-child |
| Third parent turn | first-001, second-002, third-003-parent |

Branches A and B were created from the same first turn after the second
parent turn. The test also reloaded the detached parent and forked its
second turn. That third child contained exactly the first two question
and answer pairs. No model call was made for any of the fork operations.

### Reproduction

From the parent repository root, build the ACP binary as above. Use a
temporary archive of the Desktop revision under test. The Rust probe is
a temporary integration target, separate from normal repository tests.

```sh
evidence="$PWD/docs/evidence/desktop/2026-12-23-412-native"
acp="$PWD/target/debug/aster-acp"
scratch="$(mktemp -d)"
git -C apps/desktop archive HEAD | tar -x -C "$scratch"
cp "$evidence/native_local.rs" "$scratch/crates/aster-agent-acp/tests/"
export CARGO_TARGET_DIR="$PWD/apps/desktop/target"
cd "$scratch"
cargo test --locked -p aster-agent-acp --test native_local --no-run --message-format=json > build.jsonl
probe="$(python3 -c 'import json, sys
for line in sys.stdin:
    record = json.loads(line)
    if record.get("target", {}).get("name") == "native_local" and record.get("executable"):
        print(record["executable"])' < build.jsonl)"
python3 "$evidence/relay-native.py" "$probe" "$acp"
```

## Explicitly not claimed

These results cover the adapter, native protocol and local storage on
macOS. They do not establish live provider behavior, GUI behavior,
branch management, Windows or Linux compatibility. Inherited messages
alone carry no new child-owned completion marker. Only turns completed
in the child are eligible for a further fork from that child. The
latency impact of the additional transcript reads was not measured.
