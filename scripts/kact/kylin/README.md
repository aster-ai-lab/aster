# Aster K on Kylin V10 SP1 2503

Run from the Aster checkout on Apple Silicon macOS with Python 3.11 or newer,
kact 0.7.2, Homebrew QEMU and e2fsprogs. Use a short local path for the QMP
socket. Allow space for two copies of the guest data during export. The
kact VM resource check also needs spare disk space before boot.

Use the unmodified Kylin Desktop V10 SP1 2503 x86_64 release dated 20250430.
The launcher verifies the ISO digest in `kylin_vm.py`. It makes a dedicated
kact state database and boots the live session from read-only media. Keep
the default UKUI desktop and keyboard layout. The guest uses its live user
and the separate ASTERBUILD volume. It needs no SSH service or root password.

## Offline inputs

Put these five files in a local dependency directory. The kit builder checks
the versions and digests before packing. Use regular files or hard links.

| File | Source |
| --- | --- |
| `klang-v0.9.3-linux-x64.tar.gz` | K 0.9.3 release listed in `.kact/klang-v0.9.3.sha256` |
| `ktui-v1.0.0-linux-x64.tar.gz` | KTUI release pinned in `ktui_source.py` |
| `quickjs-ng-0.18.0.zip` | QuickJS source pinned in `.kact/products.json` |
| `python.tgz` | `cpython-3.12.16+20261110-x86_64-unknown-linux-gnu-install_only_stripped.tar.gz` |
| `compiler-libc.deb` | `libc6_2.36-9+deb12u15_amd64.deb` |

The Linux K compiler needs a newer glibc than Kylin provides. The guest
extracts the three compiler runtime files into a private directory and uses
the bundled loader only when calling the verified K executable. GCC and the
installed pair run against the original guest libraries. A private include
directory avoids a repeated declaration in GCC 9's cpuid.h.

## Build and verify

Set `KYLIN_ISO` and `KYLIN_DEPS` to the absolute paths of the ISO and the
dependency directory. Use a fresh VM root for each run. The kit captures
local K sources including uncommitted changes. Its input manifest and the
resulting pair identity distinguish builds from different working trees.

```bash
export PATH="/opt/homebrew/opt/e2fsprogs/sbin:/opt/homebrew/bin:$PATH"
mkdir -p target
work=$(mktemp -d "$PWD/target/ky.XXXXXXXX")
mkdir "$work/vm"
python3 -B scripts/kact/kylin_kit.py "$work/kit" "$KYLIN_DEPS"
KACT_BUILD_DB="$work/dispatch.db" kact workflow_dispatch \
  -W .kact/kylin-k.yml -j kylin-vm -P self-hosted=-self-hosted \
  --action-offline-mode --env-file /dev/null --secret-file /dev/null \
  --env PATH="$PATH" --env KYLIN_VM_ROOT="$work/vm" \
  --env KYLIN_ISO="$KYLIN_ISO" --env KYLIN_KIT="$work/kit"
(cd "$work/vm/results" && shasum -a 256 -c SHA256SUMS)
```

The job uses `tui_pair.py` inside the guest to compile both K entry points.
It builds a test candidate with GCC at `-O0`, installs the checked seven-file
archive into `k-work/install/bin`, and tests that installation against a
loopback model. PTY tests verify the sibling ACP process, two Chinese turns,
context, exit and terminal restoration. No real provider account is needed.

The host checks the stopped disk, exports `guest.log` and verifies the
archive and receipts under `results/`. On a boot timeout inspect
`$work/vm/screen.ppm`. The guest release is recorded in `system.txt`.
The generic Linux label from kact import does not identify the live OS.

## Install the tested candidate on Kylin x86_64

Keep both executables and the embedding assets together. In the exported
results directory verify the checksums and extract to a new user directory.

```bash
sha256sum -c SHA256SUMS
mkdir -p "$HOME/.local/opt"
prefix=$(mktemp -d "$HOME/.local/opt/aster-k.XXXXXXXX")
tar -xzf aster-k-kylin-2503-x86_64.tar.gz -C "$prefix"
(cd "$prefix" && sha256sum -c SHA256SUMS)
"$prefix/aster" --version
"$prefix/aster-acp" --version
```
