# Sharing Aster Desktop and ToWork changes

The two standalone clients have separate Git histories and release pipelines.
Edit the paths in [the shared manifest](../scripts/desktop-shared.txt) under
`apps/desktop`. ToWork checks in a byte-identical snapshot under `apps/work`.
Each client builds from its own checkout without a parent path dependency.

With both submodules initialized, run these commands at the parent root.

```sh
just desktop-shared-check
just desktop-shared-sync
just desktop-shared-check
```

The first check reports drift without writing. Sync copies only changed manifest
entries from Desktop to ToWork. It stops before copying if Git reports local
changes at any destination. Review and reconcile those changes first. Removing
an entry stops synchronizing it and leaves the file in place. Review both
submodule diffs and test each client before advancing either gitlink.

The K queue, session and history scheduling logic lives in each client's `crates/aster-core/k`.
Run these commands in each `crates/aster-core` after changing its K sources.
Use the K 0.9.3 distribution pinned in that client's CI, including the
runtime license files. For intentional contract changes, replace
`--check-freeze` with `--freeze` once and review the lock diff.

```sh
k verify k/desktop.k --no-cache --solver builtin --cross-check --check-freeze k/session.lock
python3 k/generate.py "$(command -v k)"
git diff --check
```

The generated `k/desktop.c` includes the K runtime and its notices. Commit it
in each client. Cargo compiles it for the application target, so users need
neither a K installation nor a separate queue process. The Rust boundary
owns message payloads and the K core orders opaque handles in per-thread state.
History workers pass monotonic ages and watcher events to K for scan, drain,
protocol polling and backoff decisions.
The CI regeneration check compares the generated file with the committed copy.

Session dispatch, native forks, chat controls and transport share implementations.
Use localized product labels in shared UI. Keep app names, icons, prompts,
home directories, credentials, updater policies and installers with each product.
Keep generated bindings out of the manifest. Regenerate them in each workspace
after protocol changes. The check validates selected identity contracts and
source equality. Runtime coverage includes the shared
[browser scenarios](evidence/desktop/2026-12-23-e2e-models/browser.py) with
`--app desktop` and `--app work`, plus ToWork's model routing test.
