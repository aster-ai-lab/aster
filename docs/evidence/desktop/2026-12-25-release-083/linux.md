# Linux installers for Aster Desktop and ToWork 0.8.3

2026-12-25 · China Standard Time (UTC+8) · release_eligible: false

The local kact workflow produced four Debian packages. Each was copied back to the
build host, checked against its SHA-256 file, transferred to a guest of the matching
architecture and unpacked again. Both guests ran the bundled K ACP and the branded
AsterDive companion. The desktop executables underwent asset, architecture and
dynamic dependency checks. The jobs moved the packages into `dist` only after
the guest checks passed.

## Host and guests

The build host ran macOS 27.2 arm64, kact 0.6.0, Python 3.12.16, stable Rust 1.99.1
for the desktop hosts, cargo-zigbuild 0.24.1, Zig 0.17.1 and QEMU 11.1.3.
`kact vm start towork-x64-verifier` refused to start the existing VM due to
swap pressure (8,942 MiB used, threshold 4,096 MiB). That VM remained stopped.
The workflow used two disposable local QEMU guests over SSH with no Docker.
Both reported Debian 12.15. The arm64 guest used HVF and the amd64 guest used
TCG emulation.

The following Bash blocks consolidate the commands from the run, including
temporary scripts and configuration. They omit log redirection, repeated waits
and per-process scheduling. The VM preparation starts in a fresh temporary
directory under the build target. The runner used a separate SSH configuration
and a temporary key pair. A repeat run needs a populated Cargo cache and the
K build tools. Debian's `latest` URL is mutable. The table identifies the two
images actually used.

| Image | SHA-512 checked against Debian's SHA512SUMS |
| --- | --- |
| debian-12-genericcloud-arm64.qcow2 | `6222af86c153874ab682f2b9f440934eff3f15a4cc1e0066f85339d05bd3a9f871de21935fe4be91a16b4738e3edf3659f0c4ebe5e722f4f96cd44842af8828c` |
| debian-12-genericcloud-amd64.qcow2 | `13fdbdd402156a8ba32e985c5fdf25288d6be4e0adb24a99ae3201335d0ccc960cdb484dcb9378ed7706cf56f3294bba74a4e81e2def278f3e7881abbd16d368` |

```bash
set -euo pipefail
base="$PWD/target/desktop-linux"
mkdir -p "$base"
mkdir "$base/vms"
(
  cd "$base/vms"
  origin=https://cloud.debian.org/images/cloud/bookworm/latest
  for file in SHA512SUMS debian-12-genericcloud-{arm64,amd64}.qcow2; do
    curl -fsSL "$origin/$file" -o "$file"
  done
  ssh-keygen -q -t ed25519 -N '' -f key
  mkdir cloud
  echo 'instance-id: aster-package-083' > cloud/meta-data
  printf '#cloud-config\nssh_pwauth: false\ndisable_root: true\nssh_authorized_keys:\n  - %s\n' \
    "$(cat key.pub)" > cloud/user-data
  hdiutil makehybrid -o seed.iso -iso -joliet -default-volume-name CIDATA cloud
  cat > ssh_config <<EOF
Host arm64
  Port 22940
Host x64
  Port 22941
Host *
  HostName 127.0.0.1
  User debian
  IdentityFile "$PWD/key"
  IdentitiesOnly yes
  StrictHostKeyChecking accept-new
  BatchMode yes
  ConnectTimeout 45
  UserKnownHostsFile "$PWD/known_hosts"
  ConnectionAttempts 3
  ServerAliveInterval 15
  ServerAliveCountMax 6
  ControlMaster auto
  ControlPath "$PWD/socket-%h-%p"
  ControlPersist 120
EOF
  for arch in arm64 x64; do
    case "$arch" in
      arm64)
        command=(qemu-system-aarch64 -accel hvf -machine virt -cpu host
                 -bios "$(brew --prefix)/share/qemu/edk2-aarch64-code.fd")
        cpu=arm64; port=22940 ;;
      x64)
        command=(qemu-system-x86_64 -accel tcg -machine q35 -cpu max)
        cpu=amd64; port=22941 ;;
    esac
    image=debian-12-genericcloud-$cpu.qcow2
    grep "  $image$" SHA512SUMS | shasum -a 512 -c -
    test ! -e "$arch-overlay.qcow2"
    qemu-img create -q -f qcow2 -F qcow2 -b "$image" "$arch-overlay.qcow2" 12G
    "${command[@]}" -smp 2 -m 1280 -display none -monitor none \
      -nic "user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:$port-:22" \
      -serial "file:$arch-boot.log" -no-reboot -daemonize -pidfile "$arch.pid" \
      -drive "if=virtio,file=$arch-overlay.qcow2,format=qcow2" \
      -drive "if=virtio,file=seed.iso,format=raw,readonly=on"
    for retry in {1..100}; do
      if ssh -F ssh_config "$arch" 'uname -m; dpkg --print-architecture; df -h /'; then
        break
      fi
      sleep 3
    done
    ssh -F ssh_config "$arch" 'cat /etc/debian_version'
  done
)
```

## Workflow and acceptance

`scripts/build-desktop-linux.sh` uses Debian's signed APT metadata and checks
the downloads against the package index before extracting the build sysroot.
Both architectures resolved metadata on the arm64 guest with an explicit APT
target. `scripts/build-desktop-linux-debs.sh` assembled both architectures on
arm64 with `dpkg-deb --build --root-owner-group -Zxz -z6 --threads-max=2`.
Verification ran separately on each matching guest. The host builds used
independent Cargo target trees with `--locked --release`, the
`tauri/custom-protocol` feature and a GNU libc 2.36 floor. The two AsterDive
source caches matched the DeskDive 0.3.0 tarball pin
`1e87622a6bc90d403b4b21e727641f3e5f6584c814cdca63e1fe7f58d75ed2c5`.

The self-hosted jobs below are grouped by stage for readability. The two host
queues actually ran in parallel. Desktop built arm64 then x64. ToWork built x64
then arm64. A successful `083/renderer 0` preceded both host queues. Each
`linux-debs` job required successful sysroot, engine, both tenant hosts and
`083/linux-acp-<arch> 0` results. The paired companion jobs used K v0.9.2
(runtime `2cc3ef25422c`). The [renderer and ACP commands](OUTCOME.md#packaging)
ran separately and provided the inputs to the remaining jobs below.

```bash
export PATH="$PWD/target/k-dev/web-driver/bin:$PATH" PYTHONDONTWRITEBYTECODE=1
sshconf="$base/vms/ssh_config"
linux_job() {
  kact workflow_dispatch -W .kact/desktop-linux.yml -j "linux-$1" \
    -P self-hosted=-self-hosted --action-offline-mode --env DESKTOP_ARCH="$2" "${@:3}"
}
mkdir -p "$base/engine/arm64" "$base/engine/x64"
curl -fsSL https://codeload.github.com/lymvista/DeskDive/tar.gz/refs/tags/v0.3.0 \
  -o "$base/vms/asterdive-0.3.0.tar.gz"
for arch in arm64 x64; do
  cp "$base/vms/asterdive-0.3.0.tar.gz" "$base/engine/$arch/"
  linux_job sysroot "$arch" --env DESKTOP_LINUX_VM=arm64 \
    --env DESKTOP_LINUX_SSH_CONFIG="$sshconf" --env DEBIAN_MIRROR=https://mirrors.aliyun.com
  linux_job engines "$arch" --env CARGO_NET_OFFLINE=true --env CARGO_BUILD_JOBS=2 \
    --env DESKTOP_LINUX_VM="$arch" --env DESKTOP_LINUX_SSH_CONFIG="$sshconf" \
    --env DEBIAN_MIRROR=https://mirrors.aliyun.com
done
for arch in arm64 x64; do
  linux_job hosts "$arch" --env PATH="$PATH" --env CARGO_NET_OFFLINE=true --env CARGO_BUILD_JOBS=2
done
for arch in x64 arm64; do
  linux_job work "$arch" --env PATH="$PATH" --env CARGO_NET_OFFLINE=true --env CARGO_BUILD_JOBS=2
done
for arch in x64 arm64; do
  linux_job debs "$arch" --env DESKTOP_LINUX_PACKAGE_VM=arm64 \
    --env PATH="$PATH" --env CARGO_NET_OFFLINE=true --env DESKTOP_LINUX_VM="$arch" \
    --env DESKTOP_LINUX_SSH_CONFIG="$sshconf" --env DEBIAN_MIRROR=https://mirrors.aliyun.com
  (cd "dist/linux-$arch" && shasum -a 256 -c *-0.8.3-linux-"$arch".deb.sha256)
done
```

| Check | Actual result |
| --- | --- |
| `bash -n scripts/build-desktop-linux.sh` and `bash -n scripts/build-desktop-linux-debs.sh` | 2/2 exited 0 |
| `python3 tests/desktop_linux.py` | 4/4 passed, including invalid architecture and absent or mismatched guest cases |
| `python3 tests/desktop_kylin_native.py` | 4/4 passed |
| `kact --validate -W .kact/desktop-linux.yml` | 1 workflow validated |
| `git diff --check -- scripts/build-desktop-linux*.sh tests/desktop_linux.py .kact/desktop-linux.yml` | Exit 0 for the tracked diff |
| Final kact jobs | 2/2 each for `linux-sysroot`, `linux-engines`, `linux-hosts`, `linux-work`, `linux-acp` and `linux-debs` |
| Debian packages matched signed metadata | 520/520 arm64 and 522/522 amd64 |
| `scripts/check_desktop_office.py` as called by the host jobs | 20/20 embedded resources per host, 80/80 across four binaries |
| Debian archive readback | 4/4 passed version, package, architecture, launcher, Tauri DEB marker, identifiers, tenant branding, icon, desktop entry and binary comparisons. Both ToWork packages also matched the managed ACL. |
| Guest `ldd` with target sysroot libraries | 12/12 executables, no missing dependencies |
| Guest `aster-acp --build-id` and `asterdive --version` | 4/4 paired IDs and 4/4 `deskdive 0.3.0` results |
| Guest `aster-acp --config "$acl" --desktop-catalog --configured-models-only --list-provider-settings` | Both ToWork invocations exited 0 with output suppressed |
| Local package SHA-256 after final verification | 4/4 matched |

The first sysroot and engine jobs and the first arm64 ACP job read a shell script
that changed while running. They reported an unexpected EOF. The early sysroot
jobs also reported success after cleanup, so those results were discarded. An
x64 sysroot retry encountered an SSH connection reset. The final runs used the
unchanged script and the temporary SSH settings above. All four host builds
reported one dead-code warning for the Linux-unused `Blocked::Screen` and
`Blocked::Input` variants. GNU tar ignored macOS provenance extended headers
when unpacking the transfer archives. The extracted package bytes were checked
separately.

## Results

The first host queues started at 20:20:51 and 20:20:52. The reported Cargo
times are per host. The arm64 packaging job ran 21:13:41–21:24:15 (10m34s).
The x64 job ran 21:13:19–21:31:12 (17m53s). These intervals overlap and
exclude earlier guest preparation, dependency resolution and engine builds.

| Installer under `dist/linux-<arch>/` | Host compile | Bytes | SHA-256 |
| --- | --- | ---: | --- |
| `Aster-0.8.3-linux-arm64.deb` | 35m57s | 63,933,972 | `3a1f903eafc5c3e434858265b50440c1005a88e59f26e69ff275210301744e8e` |
| `Aster-0.8.3-linux-x64.deb` | 16m21s | 65,882,472 | `4c1e6d064c2b0a94872d402fa3eacdcbff74ccd5fb7645163d9b0e1d4f92858e` |
| `ToWork-0.8.3-linux-arm64.deb` | 16m34s | 67,342,056 | `e1aa21ab0a1bdc91e4ff8022e8ee445bfb79b2df974f51f974c32e374350bdde` |
| `ToWork-0.8.3-linux-x64.deb` | 35m50s | 69,322,088 | `3857a81612ab7f8ae6c301cd900dd3618d99a06f705541f6e9403fca0fd595ee` |

| Both tenants | K ACP build ID | ACP SHA-256 |
| --- | --- | --- |
| arm64 | `aster-cli-pair-v1:5025c4e6bc52435bddb480878fb69d64293af06a:aarch64-unknown-linux-gnu` | `795895c03f893aea5006ae443cdb378e6ac4bade7c6e090732a9a37ae8b8c894` |
| x64 | `aster-cli-pair-v1:5bea163a99e5541691cf36e722e55a22d8c58436:x86_64-unknown-linux-gnu` | `8774d9d6878736b501cebe3f7013699f2f2844fbf950681213f8b0f0bd15d443` |

Local logs are under `target/desktop-linux`. The final logs use
`sysroot-*.final.log`, `engines-*.final.log`, `hosts-*.log`, `work-*.log` and
`debs-*.log`. Companion and renderer logs are under `target/k-ga/083`.
After the checks, `ssh -F "$sshconf" "$arch" 'sudo -n systemctl poweroff'`
stopped both guests. Both QEMU processes exited. The two temporary base images
and overlays, cloud-init files, seed image, SSH key pair, host keys file and
temporary SSH configuration were removed. Logs, build caches and final packages
were retained.

## Explicitly not claimed

No Linux GUI session, clean system install, live provider request, OTA upgrade,
physical x86 or ARM hardware, Kylin deployment or non-Debian distribution was
tested by this packaging run. The guests checked dynamic linking against the
supplied Debian sysroot. This record does not establish that every target
installation has those libraries. It makes no claim of bit-for-bit reproducibility,
formal proof, enterprise GA, public release or update signature verification.
