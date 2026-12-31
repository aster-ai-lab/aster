#!/usr/bin/env bash
# Cross-build standalone Debian packages using Cargo, Zig and Debian's native packaging tools.
set -euo pipefail
cd "$(dirname "$0")/.."
stage=$1
arch=$2
case "$arch" in
  arm64) machine=aarch64; deb=arm64 ;;
  x64) machine=x86_64; deb=amd64 ;;
  *) echo "Expected arm64 or x64" >&2; exit 2 ;;
esac
target="$machine-unknown-linux-gnu"
export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-2}"
export CARGO_TARGET_DIR="$PWD/target/desktop-linux"
sysroot="$CARGO_TARGET_DIR/sysroot-$arch"
# The kact job runs locally. A disposable Debian VM resolves signed metadata
# and runs dpkg and the native executable checks. Only the inputs below cross.
guest() {
  if [[ -n ${DESKTOP_LINUX_SSH_CONFIG:-} ]]; then
    ssh -F "$DESKTOP_LINUX_SSH_CONFIG" "$vm" "$@"
  else
    kact vm ssh --user "${DESKTOP_LINUX_USER:-kact}" "$vm" "$@"
  fi
}
transfer() {
  if [[ -n ${DESKTOP_LINUX_SSH_CONFIG:-} ]]; then
    scp -q -F "$DESKTOP_LINUX_SSH_CONFIG" "$@"
  else
    kact vm cp --user "${DESKTOP_LINUX_USER:-kact}" "$@"
  fi
}
scratch_dir() {
  mkdir -p "$CARGO_TARGET_DIR"
  scratch=$(mktemp -d "$CARGO_TARGET_DIR/prepare-$arch.XXXXXXXX")
  remote=
  trap cleanup EXIT
}
open_guest() {
  vm=${1:-${DESKTOP_LINUX_VM:-}}
  if [[ ! $vm =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]]; then
    echo "Set DESKTOP_LINUX_VM to a running Linux guest" >&2
    exit 2
  fi
  local dir
  dir=$(guest 'mktemp -d /tmp/aster-linux.XXXXXXXX')
  [[ $dir =~ ^/tmp/aster-linux\.[a-zA-Z0-9]{8}$ ]] || exit 1
  remote=$dir
}
close_guest() {
  guest "rm -r -- '$remote'" || return 1
  remote=
}
send_payload() {
  local digest
  COPYFILE_DISABLE=1 tar -czf "$scratch/input.tar.gz" "$@"
  digest=$(shasum -a 256 "$scratch/input.tar.gz" | cut -d' ' -f1)
  transfer "$scratch/input.tar.gz" "$vm:$remote/"
  guest "cd '$remote' && echo '$digest  input.tar.gz' | sha256sum -c - && tar xzf input.tar.gz"
}
cleanup() {
  if [[ -n $remote ]]; then close_guest || echo "Check guest directory $remote" >&2; fi
  rm -r -- "$scratch"
}
check_libraries() {
  # Debian splits OpenSSL headers by architecture. Zig only sees the generic include path.
  local header
  for header in configuration.h opensslconf.h; do
    if [[ ! -e "$sysroot/usr/include/openssl/$header" ]]; then
      ln -s "../$machine-linux-gnu/openssl/$header" "$sysroot/usr/include/openssl/$header"
    fi
  done
  local libdir="$sysroot/usr/lib/$machine-linux-gnu"
  # Debian's absolute libz linker symlink would resolve against the build host.
  local zlib
  zlib=$(readlink "$libdir/libz.so")
  if [[ $zlib == "/lib/$machine-linux-gnu/"* ]]; then
    ln -sf "../../..$zlib" "$libdir/libz.so"
  fi
  test -f "$libdir/libz.so"
  export PKG_CONFIG_ALLOW_CROSS=1
  export PKG_CONFIG_SYSROOT_DIR="$sysroot"
  export PKG_CONFIG_LIBDIR="$libdir/pkgconfig:$sysroot/usr/share/pkgconfig"
  unset PKG_CONFIG_PATH
  pkg-config --print-errors --exists webkit2gtk-4.1 gtk+-3.0 ayatana-appindicator3-0.1 openssl
}

case "$stage" in
  sysroot|libraries)
    scratch_dir
    if [[ $stage == sysroot ]]; then
      open_guest
      transfer scripts/build-desktop-linux-sysroot.sh "$vm:$remote/"
      guest "cd '$remote' && sh build-desktop-linux-sysroot.sh vm-metadata '$deb'"
      transfer "$vm:$remote/records" "$scratch/"
      if ! cmp -s "$scratch/records" "$sysroot/records"; then
        mkdir -p "$sysroot"
        mv "$scratch/records" "$sysroot/records"
      fi
    fi
    test -s "$sysroot/records"
    python3 scripts/build-desktop-linux-fetch.py "$sysroot"
    if [[ ! "$sysroot/ready" -nt "$sysroot/records" ]]; then
      mkdir "$scratch/root"
      for pkg in "$sysroot"/archives/*.deb; do
        if command -v dpkg-deb >/dev/null; then
          dpkg-deb -x "$pkg" "$scratch/root"
        else
          # macOS bsdtar reads Debian's ar container and compressed data stream.
          tar -xOf "$pkg" 'data.tar.*' | tar -xf - -C "$scratch/root" \
            --exclude './usr/share/doc' --exclude './usr/share/man' --exclude './usr/share/locale'
        fi
      done
      mkdir -p "$sysroot/usr/share"
      for dir in "lib/$machine-linux-gnu" "usr/lib/$machine-linux-gnu" usr/include usr/share/pkgconfig; do
        mkdir -p "$sysroot/${dir%/*}"
        if [[ -d "$sysroot/$dir" ]]; then mv "$sysroot/$dir" "$scratch/${dir//\//-}"; fi
        mv "$scratch/root/$dir" "$sysroot/$dir"
      done
      check_libraries
      touch "$sysroot/ready"
    else
      check_libraries
    fi
    ;;
  hosts|work)
    [[ -s "$sysroot/records" && "$sysroot/ready" -nt "$sysroot/records" ]]
    check_libraries
    # Both Cargo workspaces use identical package names, versions and relative paths.
    if [[ $stage == hosts ]]; then
      app=desktop
    else
      app=work
    fi
    export CARGO_TARGET_DIR="$CARGO_TARGET_DIR/$stage"
    (
      cd "apps/$app"
      test -s apps/web/dist/index.html
      cargo zigbuild --locked --release -p aster-desktop --features tauri/custom-protocol --target "$target.2.36"
    )
    release="$CARGO_TARGET_DIR/$target/release"
    name=Aster
    if [[ $app == work ]]; then
      name=ToWork
      LC_ALL=C grep -aFq "You are ToWork," "$release/$name"
    fi
    python3 scripts/check_desktop_office.py "$release/$name" "apps/$app/apps/web/dist" "$release/build"
    ;;
  debs)
    [[ -s "$sysroot/records" && "$sysroot/ready" -nt "$sysroot/records" ]]
    version=$(python3 - <<'PYTHON'
import json
from pathlib import Path
versions = {json.loads(Path("apps", app, "apps/desktop/src-tauri/tauri.conf.json").read_text())["version"]
            for app in ("desktop", "work")}
if len(versions) != 1:
    raise SystemExit("Desktop versions differ")
print(versions.pop())
PYTHON
)
    expected=$(python3 scripts/build-desktop-acp.py "linux-$arch" --verify)
    [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && $expected =~ ^aster-cli-pair-v1:[0-9a-f]{40}:$target$ ]]
    scratch_dir
    # dpkg-deb can assemble foreign binaries. Reserve emulation for the
    # mandatory per-architecture checks on the final downloaded packages.
    open_guest "${DESKTOP_LINUX_PACKAGE_VM:-}"
    base=target/desktop-linux
    python3 scripts/build-desktop-host.py "linux-$arch" >/dev/null
    send_payload scripts/build-desktop-linux-debs.sh "target/desktop-acp/linux-$arch/aster-acp" \
      "target/desktop-host/linux-$arch/aster-desktop-host" "target/desktop-host/linux-$arch/kasr-desktop" \
      "$base/hosts/$target/release/Aster" "$base/work/$target/release/ToWork" \
      "$base/engine/$arch/desktop-$arch" "$base/engine/$arch/work-$arch" \
      apps/{desktop,work}/apps/web/dist \
      apps/{desktop,work}/apps/desktop/src-tauri/icons/128x128.png \
      apps/work/apps/desktop/src-tauri/towork.acl
    guest "cd '$remote' && bash scripts/build-desktop-linux-debs.sh '$arch' '$target' '$deb' '$version' '$expected' assemble"
    mkdir "$scratch/dist"
    for name in Aster ToWork; do
      output="$name-$version-linux-$arch.deb"
      transfer "$vm:$remote/dist/$output" "$scratch/dist/"
      transfer "$vm:$remote/dist/$output.sha256" "$scratch/dist/"
      test "$(cat "$scratch/dist/$output.sha256")" = "$(cd "$scratch/dist" && shasum -a 256 "$output")"
    done
    close_guest
    open_guest
    guest "test \"\$(dpkg --print-architecture)\" = '$deb'"
    send_payload scripts/build-desktop-linux-debs.sh "$base/sysroot-$arch/"{lib,usr/lib}/"$machine-linux-gnu/"*.so* \
      -C "$scratch" dist
    guest "cd '$remote' && bash scripts/build-desktop-linux-debs.sh '$arch' '$target' '$deb' '$version' '$expected' verify"
    mkdir -p "dist/linux-$arch"
    mv "$scratch"/dist/*.deb "$scratch"/dist/*.deb.sha256 "dist/linux-$arch/"
    ;;
  engines)
    engine="$CARGO_TARGET_DIR/engine/$arch"
    for app in desktop work; do
      script=scripts/prepare_desktop_engine.py
      if [[ $app == work ]]; then script="apps/work/$script"; fi
      python3 "$script" linux "$engine" --target "$target" --runner zigbuild
      install -m 755 "$engine/asterdive" "$engine/$app-$arch"
    done
    ;;
  acp)
    python3 scripts/build-desktop-acp.py "linux-$arch"
    ;;
  *) echo "Unknown stage" >&2; exit 2 ;;
esac
