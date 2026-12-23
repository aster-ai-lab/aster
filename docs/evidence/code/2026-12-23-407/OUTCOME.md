# FactLog writer identity on macOS exFAT (#407)

On a mounted exFAT image, both the serial reader and competing writer tests
failed before the fix. Instrumenting the failed comparison identified
`resource=writer.lock phase=acquire` and a changed inode. On this filesystem
changing permissions on an empty lock file can reassign its synthetic inode.
The old sequence also let a losing contender change permissions before locking.

Permission hardening now follows exclusive acquisition and a path check.
The new baseline comes from the locked descriptor and must match the path.
Reuse still checks the held identity. Generation errors identify the resource,
phase and changed metadata values without recording paths or fact contents.

## Checks

macOS 27.2 arm64, Rust 1.97.1, default features. With a fresh temporary
directory D and the aster-effect unit test executable as bin, run

```sh
hdiutil create -size 128m -fs ExFAT -volname Aster407 -type UDIF "$D/407.dmg"
mkdir -p "$D/volume"
hdiutil attach -nobrowse -mountpoint "$D/volume" "$D/407.dmg"
diskutil info "$D/volume"
TMPDIR="$D/volume" "$bin" serial_sync_and_read writer_fence_is_exact generation_errors_identify a_replaced_writer_lock real_child_process_observes owner_fence_uses --test-threads=1
hdiutil detach "$D/volume"
```

All six passed on exFAT, including 128 consecutive append/sync/read cycles,
writer and owner contention across processes, lock replacement, and rejection
of real JSONL extension, truncation, replacement and mtime changes.

- `cargo test --locked -p aster-effect` passed 199 tests. One helper is
  ignored when invoked alone and executed by the child-process test.
- `cargo build --locked -p aster-acp --bin aster-acp` produced the local
  companion for a two-turn check in a fresh exFAT directory. The previous
  binary failed at session creation with -32603 and a log ownership
  generation error. In a temporary harness based on the ACP unattended
  resilience fixture, the first replay incorrectly consumed scripted
  responses for auxiliary requests. After separating the four auxiliary
  requests, all six main requests and four tool-result markers passed.
  Both prompts ended normally. All 23 facts had consecutive sequence
  numbers and unique keys, including two user messages and three completed
  Bash receipts. See [the workspace case](../2026-12-23-406/OUTCOME.md).
- `cargo clippy --locked -p aster-effect --all-targets --no-deps` passed
  without warnings. Scoped `rustfmt --edition 2021 --config skip_children=true --check`
  and `git diff --check` passed. See the linked workspace case for shared
  workspace checks.

## Explicitly not claimed

The original 65-fact log had no metadata trace for the failed comparison.
The reproduced lock failure cannot establish the unique cause of that
specific interruption. No customer data, physical external disk, macOS 15,
Linux or Windows native runtime was tested. The ACP build used the current
working tree, including pre-existing local changes.
