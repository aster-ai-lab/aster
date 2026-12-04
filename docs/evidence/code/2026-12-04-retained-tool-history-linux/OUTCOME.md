# Retained tool-call recovery on Linux ARM64

The Ubuntu 24.04 ARM64 test built the locked CLI and ACP pair at PR head `d77ec8ceb7030a1fcd7abb8bc7e21656895d2355` with Studio pinned at `93fda1c8b8cb99af72f8e0c0a1073c2e609ae94c`. The host used Rust 1.97.1 and glibc 2.39. All seven changed Rust source blobs matched the PR. The legacy control used the earlier `aster-effect` writer after verifying its 44 crate files against `cd7238f0e220a741ad807954cf27a05128108006`. [Native receipts](acceptance.json)

Both cases captured compaction anchors at sequences 13 and 35. Controlled input crossed the 16 MiB fact-log limit and pruned the source result facts. The fixed writer carried forward the original identities for one `tool-error` and one `tool` line. The next ACP request kept both call and result IDs in order, matched the retained result hashes and returned `end_turn`.

The earlier writer left zero bindings for those retained lines. The fixed ACP named anchor 35 and the two missing identities. Explicit compaction recovered the same session, and its next turn returned `end_turn`. Both fixtures preserved the original workspace file bytes.

## Reproduce

The Ubuntu workspace came from `git archive` for the pinned parent and Studio revisions. The isolated native test used the existing byte-limit fixture and its loopback provider. The locked pair build took 4 minutes 43 seconds. Both native replays exited zero.

```sh
orb -m aster-recovery-e2e bash -s -- "$vm_run" < "$host_run/build-and-replay.sh"
orb -m aster-recovery-e2e bash -s -- "$vm_run" "$earlier_source" < "$host_run/replay-legacy.sh"

# Native workspace invocation inside the first script.
CARGO_PROFILE_DEV_DEBUG=0 CARGO_BUILD_JOBS=3 ASTER_CLI_PAIR_SOURCES="$vm_run/pair-files.nul" \
  cargo build --locked --offline -p aster -p aster-acp --bin aster --bin aster-acp
python3 -B "$vm_run/probe/363-native-fixed.py" "$vm_run/probe" "$vm_run/qualified" "$vm_run/replayed" fixed

# The second script builds its helper with the earlier Effect crate.
cargo build --locked --offline -p aster-effect
python3 -B "$vm_run/probe/363-native-fixed.py" "$vm_run/legacy-probe" "$vm_run/qualified" "$vm_run/legacy-replayed" legacy
```

## Explicitly not claimed

The three historical B13 logs and a public release containing the fix remain pending. This local replay uses glibc 2.39. Release qualification retains its separate glibc 2.31 baseline. [Issue #363](https://github.com/aster-ai-lab/aster/issues/363)
