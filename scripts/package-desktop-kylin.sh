#!/usr/bin/env bash
# Runs in a fresh Linux staging directory. Input is only the selected app payloads.
set -euo pipefail
machine=$1
case "$machine" in
  x86_64) elf=62 ;;
  aarch64) elf=183 ;;
  *) exit 2 ;;
esac
export LC_ALL=C.UTF-8
diff -u <(cut -c67- files.sha256 | sort) <(find Aster ToWork ! -type d | sort)
sha256sum -c files.sha256
if ! command -v flatpak >/dev/null || ! command -v ostree >/dev/null; then
  # Use the guest's signed APT indexes without changing its installed packages.
  mkdir -p archives/partial tools
  apt-get -o Dir::Cache::archives="$PWD/archives" -o Debug::NoLocking=true \
    --download-only -y --no-install-recommends install flatpak ostree
  for pkg in archives/*.deb; do dpkg-deb -x "$pkg" tools; done
  export PATH="$PWD/tools/usr/bin:$PATH"
  export LD_LIBRARY_PATH="$PWD/tools/usr/lib/$(uname -m)-linux-gnu"
  if test -x tools/usr/libexec/flatpak-validate-icon; then
    export FLATPAK_VALIDATE_ICON="$PWD/tools/usr/libexec/flatpak-validate-icon"
  fi
fi
ostree --repo=verify init --mode=archive
mkdir results
for name in Aster ToWork; do
  case "$name" in
    Aster) id=ai.aster.client ;;
    ToWork) id=com.toyou.towork.client ;;
  esac
  cat >"$name/metadata" <<META
[Application]
name=$id
runtime=org.gnome.Platform/$machine/50
sdk=org.gnome.Sdk/$machine/50
META
  flatpak build-finish --no-inherit-permissions --command="$name" --share=network --share=ipc \
    --socket=wayland --socket=fallback-x11 --socket=pulseaudio --device=dri --filesystem=home \
    --talk-name=org.freedesktop.Notifications --talk-name=org.kde.StatusNotifierWatcher \
    --own-name='org.kde.StatusNotifierItem.*' "$name"
  # The trusted product icons are checked inside the VM, without nested user namespaces.
  flatpak build-export --disable-sandbox --arch="$machine" repo "$name" stable
  flatpak build-bundle --arch="$machine" --runtime-repo=https://flathub.org/repo/flathub.flatpakrepo \
    repo "results/$name.flatpak" "$id" stable
  flatpak build-import-bundle verify "results/$name.flatpak"
  ostree --repo=verify checkout -U "app/$id/$machine/stable" "readback-$name"
  root="readback-$name"
  cmp "$name/metadata" "$root/metadata"
  grep -Fxq "command=$name" "$root/metadata"
  grep -Fxq "Exec=$name" "$root/export/share/applications/$id.desktop"
  icon="share/icons/hicolor/128x128/apps/$id.png"
  cmp "$name/files/$icon" "$root/export/$icon"
  diff -r "$name/files" "$root/files"
  for bin in "$name" aster-acp asterdive; do test -x "$root/files/bin/$bin"; done
  for path in "$root/files/bin/$name" "$root/files/bin/aster-acp" "$root/files/bin/asterdive" "$root/files/lib/"*.so.*; do
    test "$(od -An -tu2 -j18 -N2 "$path" | tr -d ' ')" = "$elf"
  done
  echo "Verified $id $machine"
done
(cd results && sha256sum Aster.flatpak ToWork.flatpak >SHA256SUMS)
