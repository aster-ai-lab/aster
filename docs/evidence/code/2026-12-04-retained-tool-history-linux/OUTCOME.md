# Retained tool-call recovery on Linux ARM64

The Ubuntu 24.04 ARM64 test built the locked CLI and ACP pair at PR head `d77ec8ceb7030a1fcd7abb8bc7e21656895d2355` with Studio pinned at `93fda1c8b8cb99af72f8e0c0a1073c2e609ae94c`. The host used Rust 1.97.1 and glibc 2.39. All seven changed Rust source blobs matched the PR. The legacy control used the earlier `aster-effect` writer after verifying its 44 crate files against `cd7238f0e220a741ad807954cf27a05128108006`. [Native receipts](acceptance.json)

Both cases captured compaction anchors at sequences 13 and 35. Controlled input crossed the 16 MiB fact-log limit and pruned the source result facts. The fixed writer carried forward the original identities for one `tool-error` and one `tool` line. The next ACP request kept both call and result IDs in order, matched the retained result hashes and returned `end_turn`.

The earlier writer left zero bindings for those retained lines. The fixed ACP named anchor 35 and the two missing identities. Explicit compaction recovered the same session, and its next turn returned `end_turn`. Both fixtures preserved the original workspace file bytes.

## Published Linux controls

The official Linux ARM64 CLI 0.5.0 bundle verified its GitHub asset digest, binary checksums, and shared build identity. Its ACP 9.4.0 produced `-32603` with `fact schema: retained tool results have no original calls` after a cold resume of the pruned fixture. The matching unpruned control returned `end_turn`. The pruned fixture retained the same ordered pair of line digests as the fixed replay. [CLI 0.5.0](https://github.com/aster-ai-lab/aster/releases/tag/aster-cli-v0.5.0)

The separately published ACP 9.3.0 Linux musl ARM64 binary produced the same schema error when the fixture continued in one ACP process. Its unpruned control returned `end_turn`. An interrupted cold-resume variant encountered an unknown required `compaction.pruned` fact while loading the session. The Linux ARM64 CLI 0.3.9 bundle verified as a different pair, with bundled ACP 9.2.7. Its cold-resume control passed before pruning and encountered the same load error after pruning. [Standalone ACP 9.3.0](https://github.com/aster-ai-lab/aster/releases/tag/aster-acp-v9.3.0) · [CLI 0.3.9](https://github.com/aster-ai-lab/aster/releases/tag/aster-cli-v0.3.9)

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

# Published Linux replays from the same Ubuntu source directory.
python3 -B "$published_run/363-real-facts.py" "$vm_run/legacy-probe" "$released_pair" "$control_run" control
python3 -B "$published_run/363-real-facts.py" "$vm_run/legacy-probe" "$released_pair" "$pruned_run" pruned
python3 -B "$original_run/363-native-same-process.py" "$vm_run/legacy-probe" \
  "$standalone_acp" "$original_control_run" control
python3 -B "$original_run/363-native-same-process.py" "$vm_run/legacy-probe" \
  "$standalone_acp" "$original_pruned_run" pruned
```

## Explicitly not claimed

The three historical B13 logs and a public release containing the fix remain pending. This local replay uses glibc 2.39. Release qualification retains its separate glibc 2.31 baseline. [Issue #363](https://github.com/aster-ai-lab/aster/issues/363)
