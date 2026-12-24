#!/usr/bin/env bash
# Cross-compile on the host and export native Flatpak bundles in a kact Linux VM.
set -euo pipefail
cd "$(dirname "$0")/.."
case "${1:-build}" in
  build|package) stage=${1:-build} ;;
  *) echo "Expected build or package" >&2; exit 2 ;;
esac
case "${2:-all}" in
  all) arches=(arm64 x64) ;;
  arm64|x64) arches=("$2") ;;
  *) echo "Expected x64, arm64 or all" >&2; exit 2 ;;
esac
vm=${KYLIN_VM:?Set KYLIN_VM to a running kact Linux VM}
user=${KYLIN_USER:-kact}
guest() { kact vm ssh --user "$user" "$vm" "$@"; }
copy() {
  # SCP can lose its SSH connection while the VM is busy compressing a bundle.
  kact vm cp --user "$user" "$@" || {
    local rc=$?
    if [[ $rc != 255 ]]; then return "$rc"; fi
    kact vm cp --user "$user" "$@"
  }
}
guest 'test "$(uname -s)" = Linux && { { command -v flatpak && command -v ostree; } || command -v apt-get; }'
if [[ $stage == package ]]; then
  expected=$(target/release/aster-acp --build-id)
  [[ $expected == aster-cli-pair-v1:*:* ]]
fi
version=$(python3 - <<'PY'
import json
from pathlib import Path
versions = {json.loads(Path("apps", app, "apps/desktop/src-tauri/tauri.conf.json").read_text(encoding="utf-8"))["version"]
            for app in ("desktop", "work")}
if len(versions) != 1:
    raise SystemExit("Desktop versions differ")
print(versions.pop())
PY
)
base="$PWD/target/desktop-linux"
mkdir -p "$base"
scratch=$(mktemp -d "$PWD/target/kylin.XXXXXXXX")
remote=
cleanup() {
  if [[ -n $remote ]]; then guest "rm -r -- '$remote'" || echo "Check guest directory $remote" >&2; fi
  rm -r -- "$scratch"
}
trap cleanup EXIT
open_remote() {
  local dir
  dir=$(guest 'mktemp -d /tmp/kylin.XXXXXXXX')
  [[ $dir =~ ^/tmp/kylin\.[a-zA-Z0-9]{8}$ ]] || exit 1
  remote=$dir
}
close_remote() {
  guest "rm -r -- '$remote'"
  remote=
}
for arch in "${arches[@]}"; do
  sysroot="$base/sysroot-$arch"
  if [[ -f $sysroot/ready ]]; then continue; fi
  [[ ! -e $sysroot ]] || { echo "Incomplete sysroot at $sysroot" >&2; exit 1; }
  case "$arch" in
    arm64) deb=arm64 ;;
    x64) deb=amd64 ;;
  esac
  open_remote
  copy scripts/build-desktop-linux-sysroot.sh "$vm:$remote/"
  guest "cd '$remote' && sh build-desktop-linux-sysroot.sh vm-metadata '$deb'"
  cache="$scratch/sysroot-$arch"
  mkdir "$cache"
  copy "$vm:$remote/records" "$cache/"
  close_remote
  python3 scripts/build-desktop-linux-fetch.py "$cache"
  root="$scratch/root-$arch"
  mkdir "$root"
  for pkg in "$cache"/archives/*.deb; do
    tar -xOf "$pkg" 'data.tar.*' | tar -xf - -C "$root" \
      --exclude './usr/share/doc' --exclude './usr/share/man' --exclude './usr/share/locale'
  done
  mkdir -p "$cache/usr/share"
  mv "$root/lib" "$cache/"
  mv "$root/usr/lib" "$root/usr/include" "$cache/usr/"
  mv "$root/usr/share/pkgconfig" "$cache/usr/share/"
  touch "$cache/ready"
  mv "$cache" "$sysroot"
done
if [[ $stage == build ]]; then
  bun install --no-save --filter @aster-ai-lab/office
  (cd packages/office && OFFICE_KERNEL_REQUIRED=1 bun run build)
  for app in desktop work; do
    pnpm --dir "apps/$app/apps/web" install --frozen-lockfile
    pnpm --dir "apps/$app/apps/web" build
  done
fi
for arch in "${arches[@]}"; do
  case "$arch" in
    x64) machine=x86_64 ;;
    arm64) machine=aarch64 ;;
  esac
  if [[ $stage == build ]]; then
    for step in acp engines hosts work; do
      bash scripts/build-desktop-linux.sh "$step" "$arch"
    done
  fi
  target="$machine-unknown-linux-gnu"
  if [[ $stage == package ]]; then
    LC_ALL=C grep -aFq "${expected%:*}:$target" "$base/$target/release/aster-acp" ||
      { echo "Cached $arch ACP differs from the local release build" >&2; exit 1; }
  fi
  sysroot="$base/sysroot-$arch"
  payload="$scratch/$arch"
  mkdir "$payload"
  cp scripts/package-desktop-kylin.sh "$payload/package.sh"
  for name in Aster ToWork; do
    case "$name" in
      Aster) app=desktop; host=hosts; id=ai.aster.client ;;
      ToWork) app=work; host=work; id=com.toyou.towork.client ;;
    esac
    src="apps/$app/apps/desktop/src-tauri"
    files="$payload/$name/files"
    mkdir -p "$files/bin" "$files/lib" "$files/share/applications" "$files/share/icons/hicolor/128x128/apps"
    install -m755 "$base/$host/$target/release/$name" "$files/bin/$name"
    python3 scripts/check_desktop_office.py "$files/bin/$name" "apps/$app/apps/web/dist" "$base/$host/$target/release/build"
    install -m755 "$base/$target/release/aster-acp" "$files/bin/aster-acp"
    install -m755 "$base/engine/$arch/$app-$arch" "$files/bin/asterdive"
    if [[ $app == work ]]; then
      LC_ALL=C grep -aFq 'You are ToWork,' "$files/bin/$name"
      install -m644 "$src/towork.acl" "$files/bin/towork.acl"
    fi
    for pair in libxdo3:libxdo.so.3 libayatana-appindicator3-1:libayatana-appindicator3.so.1 \
      libayatana-ido3-0.4-0:libayatana-ido3-0.4.so.0 libayatana-indicator3-7:libayatana-indicator3.so.7 \
      libdbusmenu-glib4:libdbusmenu-glib.so.4 libdbusmenu-gtk3-4:libdbusmenu-gtk3.so.4; do
      pkg=${pair%:*}
      lib=${pair#*:}
      install -m644 "$sysroot/usr/lib/$machine-linux-gnu/$lib" "$files/lib/$lib"
      mkdir -p "$files/share/doc/$pkg"
      ar p "$sysroot/archives/${pkg}_"*.deb data.tar.xz | tar -xJOf - "./usr/share/doc/$pkg/copyright" >"$files/share/doc/$pkg/copyright"
      test -s "$files/share/doc/$pkg/copyright"
    done
    install -m644 "$src/icons/128x128.png" "$files/share/icons/hicolor/128x128/apps/$id.png"
    cat >"$files/share/applications/$id.desktop" <<DESKTOP
[Desktop Entry]
Type=Application
Name=$name
Exec=$name
Icon=$id
Categories=Development;Utility;
Terminal=false
DESKTOP
  done
  (cd "$payload" && find Aster ToWork -type f -exec shasum -a 256 {} + >files.sha256)
  open_remote
  COPYFILE_DISABLE=1 tar --no-xattrs --no-mac-metadata -czf "$scratch/payload.tar.gz" -C "$payload" .
  copy "$scratch/payload.tar.gz" "$vm:$remote/"
  guest "cd '$remote' && tar xzf payload.tar.gz && bash package.sh '$machine'"
  copy "$vm:$remote/results" "$payload/"
  (cd "$payload/results" && shasum -a 256 -c SHA256SUMS)
  close_remote
  dest="dist/kylin-$arch"
  mkdir -p "$dest"
  for name in Aster ToWork; do
    file="$name-$version-kylin-$arch.flatpak"
    mv "$payload/results/$name.flatpak" "$dest/$file"
    (cd "$dest" && shasum -a 256 "$file" >"$file.sha256")
  done
done
