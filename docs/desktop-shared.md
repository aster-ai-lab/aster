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

Session dispatch, native forks, chat controls and transport share implementations.
Use localized product labels in shared UI. Keep app names, icons, prompts,
home directories, credentials, updater policies and installers with each product.
Keep generated bindings out of the manifest. Regenerate them in each workspace
after protocol changes. The check validates selected identity contracts and
source equality. Runtime coverage includes the shared
[browser scenarios](evidence/desktop/2026-12-23-e2e-models/browser.py) with
`--app desktop` and `--app work`, plus ToWork's model routing test.
