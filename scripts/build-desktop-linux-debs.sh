#!/bin/bash
# Run in a fresh staging directory in the target Debian VM.
set -euo pipefail
export LC_ALL=C
arch=$1
target=$2
deb=$3
version=$4
expected=$5
phase=${6:-verify}
case "$arch" in
  arm64) test "$deb" = arm64; machine=aarch64; elf_machine=183 ;;
  x64) test "$deb" = amd64; machine=x86_64; elf_machine=62 ;;
  *) exit 2 ;;
esac
test "$target" = "$machine-unknown-linux-gnu"
case "$phase" in
  assemble) mkdir dist ;;
  verify) test "$(dpkg --print-architecture)" = "$deb" ;;
  *) exit 2 ;;
esac
work="$PWD/target/desktop-linux"
sysroot="$work/sysroot-$arch"
libpath="$sysroot/usr/lib/$machine-linux-gnu:$sysroot/lib/$machine-linux-gnu"
export HOME="$PWD/home"
mkdir "$HOME"
for app in desktop work; do
  if [[ $app == desktop ]]; then
    host_dir=hosts
    name=Aster
    package=aster-desktop
    identifier=ai.aster.client
    other_identifier=com.toyou.towork.client
    other_name=ToWork
    publisher=aster-ai-lab
  else
    host_dir=work
    name=ToWork
    package=towork
    identifier=com.toyou.towork.client
    other_identifier=ai.aster.client
    other_name=Aster
    publisher=kense-labs
  fi
  stage="$PWD/stage-$app"
  readback="$PWD/verify-$app"
  install_dir="opt/$package"
  src="apps/$app/apps/desktop/src-tauri"
  output="$name-$version-linux-$arch.deb"
  if [[ $phase == verify ]]; then
    (cd dist && sha256sum -c "$output.sha256")
    test "$(dpkg-deb -f "dist/$output" Architecture)" = "$deb"
    dpkg-deb -x "dist/$output" "$readback"
    for binary in "$name" aster-acp aster-desktop-host kasr-desktop asterdive; do
      full="$readback/$install_dir/$binary"
      LD_LIBRARY_PATH="$libpath" ldd "$full" > links
      if grep 'not found' links; then exit 1; fi
    done
    id=$(LD_LIBRARY_PATH="$libpath" "$readback/$install_dir/aster-acp" --build-id)
    test "$id" = "$expected"
    echo "$name $arch $id"
    LD_LIBRARY_PATH="$libpath" "$readback/$install_dir/asterdive" --version
    if [[ $app == work ]]; then
      LD_LIBRARY_PATH="$libpath" "$readback/$install_dir/aster-acp" --config "$readback/$install_dir/towork.acl" \
        --desktop-catalog --configured-models-only --list-provider-settings >/dev/null
    fi
    continue
  fi
  mkdir -p "$stage/DEBIAN" "$stage/usr/share/applications" "$stage/usr/bin" "$stage/$install_dir"
  cat >"$stage/DEBIAN/control" <<EOF
Package: $package
Version: $version
Section: utils
Priority: optional
Architecture: $deb
Maintainer: $publisher
Depends: libc6 (>= 2.36), libgcc-s1, libwebkit2gtk-4.1-0, libgtk-3-0, libayatana-appindicator3-1, libxdo3, librsvg2-2, libssl3, libasound2, ca-certificates
Description: $name desktop client
EOF
  cat >"$stage/usr/share/applications/$package.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=$name
Exec=/usr/bin/$package
Icon=$package
Categories=Development;Utility;
Terminal=false
EOF
  icon="usr/share/icons/hicolor/128x128/apps/$package.png"
  install -Dm644 "$src/icons/128x128.png" "$stage/$icon"
  install -m755 "$work/$host_dir/$target/release/$name" "$stage/$install_dir/$name"
  # Match the Tauri bundler so the updater selects its Debian installation path.
  marker=__TAURI_BUNDLE_TYPE_VAR_
  mapfile -t offsets < <(grep -aobF "${marker}UNK" "$stage/$install_dir/$name" | cut -d: -f1)
  test "${#offsets[@]}" = 1
  printf DEB | dd of="$stage/$install_dir/$name" bs=1 seek="$((offsets[0] + ${#marker}))" conv=notrunc status=none
  install -m755 "target/desktop-acp/linux-$arch/aster-acp" "$stage/$install_dir/aster-acp"
  install -m755 "target/desktop-host/linux-$arch/aster-desktop-host" "$stage/$install_dir/aster-desktop-host"
  install -m755 "target/desktop-host/linux-$arch/kasr-desktop" "$stage/$install_dir/kasr-desktop"
  install -m755 "$work/engine/$arch/$app-$arch" "$stage/$install_dir/asterdive"
  cp -R "apps/$app/apps/web/dist" "$stage/$install_dir/web"
  ln -s "/$install_dir/$name" "$stage/usr/bin/$package"
  if [[ $app == work ]]; then
    install -m644 "$src/towork.acl" "$stage/$install_dir/towork.acl"
  fi
  dpkg-deb --build --root-owner-group -Zxz -z6 --threads-max=2 "$stage" "dist/$output"
  test "$(dpkg-deb -f "dist/$output" Architecture)" = "$deb"
  test "$(dpkg-deb -f "dist/$output" Version)" = "$version"
  test "$(dpkg-deb -f "dist/$output" Package)" = "$package"
  dpkg-deb -x "dist/$output" "$readback"
  test "$(readlink "$readback/usr/bin/$package")" = "/$install_dir/$name"
  test "$(dd if="$readback/$install_dir/$name" bs=1 skip="${offsets[0]}" count="$((${#marker} + 3))" status=none)" = "${marker}DEB"
  if ! grep -aFq "$identifier" "$readback/$install_dir/$name"; then
    # LLVM also emits ai.aster.client as two overlapping x86_64 stores to [r15+7] and [r15].
    [[ $app == desktop && $arch == x64 ]]
    grep -aFq $'\x48\xb8r.client\x49\x89\x47\x07\x48\xb8ai.aster\x49\x89\x07' "$readback/$install_dir/$name"
  fi
  if [[ $app == work ]]; then
    grep -aFq 'You are ToWork,' "$readback/$install_dir/$name"
  elif grep -aFq 'You are ToWork,' "$readback/$install_dir/$name"; then
    exit 1
  fi
  if grep -aFq "$other_identifier" "$readback/$install_dir/$name"; then exit 1; fi
  grep -aFq "$name" "$readback/$install_dir/asterdive"
  if grep -aFq "$other_name" "$readback/$install_dir/asterdive"; then exit 1; fi
  cmp "$src/icons/128x128.png" "$readback/$icon"
  cmp "$stage/usr/share/applications/$package.desktop" "$readback/usr/share/applications/$package.desktop"
  if [[ $app == work ]]; then cmp "$src/towork.acl" "$readback/$install_dir/towork.acl"; fi
  for binary in "$name" aster-acp aster-desktop-host kasr-desktop asterdive; do
    full="$readback/$install_dir/$binary"
    test -x "$full"
    cmp "$stage/$install_dir/$binary" "$full"
    test "$(od -An -tu2 -j18 -N2 "$full" | tr -d ' ')" = "$elf_machine"
  done
  (cd dist && sha256sum "$output" >"$output.sha256" && sha256sum -c "$output.sha256")
done
