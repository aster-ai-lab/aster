# Kylin native desktop packaging, 2026-12-24

Sources at c9040a3e6 plus local changes, Desktop 94b1619 and Work 19507633.
macOS arm64, Rust 1.97.1, cargo-zigbuild 0.24.1, Zig 0.17.1,
bsdtar 3.5.3, local Ubuntu 24.04 x86_64 kact VM under QEMU TCG.
The kact v0.7.1 macOS arm64 archive passed the release SHA256SUMS check.
The packaging run used the verified executable first on PATH. No Docker
invocations in the Kylin workflow.

## Commands and checks

```sh
kact workflow_dispatch -W .kact/desktop-kylin.yml -j kylin \
  -P self-hosted=-self-hosted --action-offline-mode --env PATH="$PATH" \
  --env KYLIN_VM=towork-x64-verifier --env KYLIN_USER=ubuntu \
  --env KYLIN_STAGE=package --env DESKTOP_ARCH=all
python3 -B tests/desktop_kylin_native.py
bash -n scripts/build-desktop-kylin.sh
bash -n scripts/package-desktop-kylin.sh
sh -n scripts/build-desktop-linux-sysroot.sh
git diff --check
for arch in arm64 x64; do
  python3 scripts/build-desktop-linux-fetch.py "target/desktop-linux/sysroot-$arch"
  (cd "dist/kylin-$arch" && shasum -a 256 -c *.sha256)
done
```

Four focused tests passed. In separate disposable guest directories,
`sh build-desktop-linux-sysroot.sh vm-metadata arm64` resolved 463 arm64
and 57 architecture-independent records. The amd64 run resolved 465 amd64
and 57 independent records. Both completed without APT configuration warnings
after the empty configuration directory change. One concurrent SCP transfer
failed with exit 255 and succeeded when retried. The host verified the hashes
of 520 and 522 cached packages respectively. A separate ARM64 extraction
of the cached packages with bsdtar produced the WebKitGTK 4.1 linker input.

The packaging run reused local Linux hosts (tauri/custom-protocol), ACP,
engine and sysroots. The host checked 20 embedded resources per binary.
The ACP build ID hash was 5e41aadc257ac4e53441da1a3966344ec978d63f for both
target triples. In the Ubuntu guest the two x86_64 payloads passed
`aster-acp --build-id` and `asterdive --version` (deskdive 0.3.0).
`aster-acp --config towork.acl --desktop-catalog --configured-models-only --list-provider-settings`
also exited successfully with an isolated HOME and output discarded.

## Rebuild history

An earlier invocation returned success but Bash reported an unexpected EOF
after packaging because the script was edited during execution. A subsequent
transfer with only --no-xattrs added AppleDouble entries and was stopped.
The final run used a fixed script snapshot with COPYFILE_DISABLE, --no-xattrs,
--no-mac-metadata and a complete path comparison before hashing. The test
with an extra ._bin file failed closed before export.

## Final package results

17:22:54–17:53:04 CST, about 30 minutes 10 seconds for the final packaging
run. kact exited zero, both script checksums stayed unchanged, and all four
bundles passed import, OSTree checkout, metadata, exported launcher and icon,
payload comparison, ELF architecture and local SHA-256 checks. Each guest
import emitted GLib/OSTree critical diagnostics for null arguments, including
_ostree_repo_get_remote. Import returned zero and all four checkouts matched.
The VM was stopped and its temporary package directories were absent.

```text
d544fbeb9e895fa2021cf520bd8404f4db16e52db1d718332f00ee8655518827  Aster-0.8.2-kylin-arm64.flatpak
3e43ab53b66a9f5fa57ef8b40529ee3a8a50adb13910e3503759963eb8451e92  ToWork-0.8.2-kylin-arm64.flatpak
57a26ac967d7e6ad6fd1a487ba4a6f11874f64635b017c2ebb031691079481ae  Aster-0.8.2-kylin-x64.flatpak
492379304c67f2adce966f00a6026d9d47d60fda325537eac53accd284ae78b4  ToWork-0.8.2-kylin-x64.flatpak
```

## Explicitly not claimed

No Kylin host, GNOME runtime installation, graphical launch, IME, tray,
model request or document editing test. No ARM64 program execution.
The complete build from empty caches was not run. The earlier full build
was stopped on request. The automatic SCP retry was not fault-injected. No public release,
updates or signatures.
