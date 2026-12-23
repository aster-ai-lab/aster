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
    mkdir -p "$sysroot"
    prepare() {
      docker run --rm --platform "linux/$deb" -v "$sysroot:/output" \
        -v "$PWD/scripts/build-desktop-linux-sysroot.sh:/prepare.sh:ro" \
        debian:bookworm-slim sh /prepare.sh "$1"
    }
    if [[ $stage == sysroot ]]; then prepare metadata; fi
    python3 scripts/build-desktop-linux-fetch.py "$sysroot"
    if [[ ! "$sysroot/ready" -nt "$sysroot/records" ]]; then prepare extract; fi
    check_libraries
    ;;
  hosts|work)
    test -f "$sysroot/ready"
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
    if [[ $app == desktop ]]; then
      python3 scripts/check_desktop_office.py "$CARGO_TARGET_DIR/$target/release/Aster"
    else
      grep -aFq "You are ToWork," "$CARGO_TARGET_DIR/$target/release/ToWork"
    fi
    ;;
  debs)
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
    expected=$(target/release/aster-acp --build-id)
    [[ $expected == aster-cli-pair-v1:*:aarch64-apple-darwin ]]
    mkdir -p "dist/linux-$arch"
    docker run --rm --network=none --platform "linux/$deb" -v "$PWD:/src:ro" \
      -v "$PWD/dist/linux-$arch:/dist" -w /src debian:bookworm-slim \
      bash scripts/build-desktop-linux-debs.sh "$arch" "$target" "$deb" "$version" "${expected%:*}:$target"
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
    cargo zigbuild --locked --release -p aster-acp --bin aster-acp --target "$target.2.31"
    ;;
  *) echo "Unknown stage" >&2; exit 2 ;;
esac
