# Recovery after a denied tool on a mounted macOS workspace (#406)

## What failed

A non-Git scan descends from an anchored root descriptor. A denied read of
a volume-private index made every workspace baseline incomplete. The tool
itself could succeed, but its incomplete effects could not establish fresh
information. A real Core test with a blocked directory reproduced the misleading
`run.tool_refusal_cycle` after a denied read and successful Bash listing.
This differs from the known, bounded path overflow in #372.

On macOS the scanner now excludes only a no-follow directory at the
workspace root named exactly `.Spotlight-V100` or `.fseventsd` when the
workspace is mounted on a different device from its parent, the directory
is on that volume, and opening it returns permission denied. Readable copies,
nested paths, ordinary protected directories, symlinks and stat failures
retain their previous handling.

A successful alternative whose effects remain incomplete without a
budget overflow still stops recovery. Its diagnostic now identifies the
unverified tool and points to workspace permissions and observation limits.
Neither the settled-information rule nor the mutation evidence rule changed.

## Verification

macOS arm64, Rust 1.97.1, default features, `RUST_MIN_STACK=16777216`.

- Before the fix, `cargo test --locked -p aster-core --lib refused_read_then_authorized_bash`
  failed 1/1. The expected observation diagnostic was missing.
- `cargo test --locked -p aster-core --lib -- refused_read_then_authorized_bash private_volume_indexes_need unreadable_subdirectories refusal_cycle same_batch_duplicate_reads_and_denied_reads --test-threads=1`
  passed 28/28. The macOS permission fixture supplies a different device ID
  to model a mounted root and uses real mode-000 directories. The session
  fixture exercises a boundary refusal, Bash listing, Bash read and the
  returned guide content at the next model turn. Repeated refusals still stop.
- Using the resulting lib test executable as `bin`,
  `"$bin" --test-threads=1 receipt_preimages_bind_known_nongit_and_dirty_git_bytes_without_rewrite_progress receipt_preimages_use_complete_nongit_absence_for_creation_and_known_bytes_for_deletion non_git_delta_sees_preserved_mtime_writes_and_keeps_all_forty_paths nongit_watch_skips_cargo_target_and_cache_dirs_while_tracking_plain_target_and_source symlink_identity_hashes_only_its_target_spelling_and_never_external_contents`
  passed 5/5 on APFS.
- `TMPDIR="$exfat_volume" "$bin" --test-threads=1 refused_read_then_authorized_bash`
  passed 1/1 under a temporary exFAT mount with the #407 fix present.
  The permission-negative case runs only where chmod actually denies reads.
- Built the current ACP using `cargo build --locked -p aster-acp --bin aster-acp`.
  A temporary Rust probe adapted the loopback gateway and stdio client from
  `crates/code/acp/tests/unattended_resilience_e2e.rs`. The probe command
  was `TEST_ACP="$binary" SCRATCH_WORKSPACE="$workspace" "$probe" --nocapture`.
  For each clean session it initialized ACP, set yolo mode in a disposable
  workspace and sent two prompts. The gateway scripted six streaming responses
  (read outside the workspace, Bash ls, Bash cat, final text, Bash printf,
  final text) and handled auxiliary non-stream calls independently.
  The old binary failed 1/1 on a temporary APFS volume root with a mode-000
  `.fseventsd`. Its listing succeeded with incomplete effects and the first
  prompt returned -32603 `run.tool_refusal_cycle`. The new binary passed 2/2
  on that volume and an empty subdirectory on a mounted exFAT disk image.
  Each session returned two `end_turn` results. Four main-stream assertions
  verified the boundary denial, listed filename, guide bytes and follow-up
  output. Each log contained 23 consecutive facts with unique keys, including
  two user messages, one complete denial and three complete Bash successes.
- `rustfmt --edition 2021 --config skip_children=true --check` on the five
  changed Rust files and `git diff --check` on those paths passed.

## Shared workspace checks for #406 and #407

- `cargo clippy --locked -p aster-core --all-targets --no-deps` passed with
  existing warnings. In the affected files, the unchanged
  `directory_entries` return type in `identity.rs` triggers type complexity.
  An older test in `convergence.rs` holds a guard at line 1616 across
  session close. Follow up separately by scoping that guard before close
  and considering a named return type. No warning pointed to new lines.
- `cargo fmt --all -- --check` reported pre-existing differences confined to
  `crates/code/core/src/tools/builtin/web_search.rs` and
  `crates/code/core/src/tools/builtin/web_search/tests.rs`. The working tree
  contains unrelated edits, including those files. They were left intact.
- `cargo check --locked -p aster-core --features ci-all,deep-live` and
  `cargo check --locked --workspace --all-targets` passed with warnings on
  macOS arm64. Cargo flagged future compatibility for block 0.1.6 and
  proc-macro-error2 2.0.1. These commands used the current working tree.

## Explicitly not claimed

The native checks used equivalent fixtures. macOS denied creation of
`.Spotlight-V100` at the temporary volume root, so the exact name was
tested in the permission fixture and the mount boundary separately with
`.fseventsd`. No customer disk, live model, Studio GUI, Linux or Windows
runtime was exercised. The disposable probe was local to this verification.
