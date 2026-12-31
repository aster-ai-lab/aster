#!/bin/bash
# Cross-build NSIS on macOS with cargo-xwin. The public pair and both clients share the same ACP.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
export PATH="/opt/homebrew/opt/rustup/bin:/opt/homebrew/opt/llvm/bin:/opt/homebrew/opt/lld@22/bin:$HOME/.local/share/kwork-toolchain/bin:$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
stage="${1:-all}"
arch="${WINDOWS_ARCH:-x64}"
case "$arch" in
  x64)
    target=x86_64-pc-windows-msvc
    export XWIN_ARCH=x86_64
    cache="${CARGO_TARGET_DIR:-$root/target/kact-win64}"
    ;;
  arm64)
    target=aarch64-pc-windows-msvc
    export XWIN_ARCH=aarch64
    cache="${CARGO_TARGET_DIR:-$root/target/kact-win-arm64}"
    export XWIN_CACHE_DIR="${XWIN_CACHE_DIR:-$cache/toolchain}"
    ;;
  *) echo "Unsupported Windows architecture: $arch" >&2; exit 2 ;;
esac
export CARGO_TARGET_DIR="$cache"
acp="$root/target/desktop-acp/win32-$arch/aster-acp.exe"
desktop="$root/apps/desktop"
if [[ $# == 3 && $2 == --k-pair ]]; then
  [[ $arch == x64 && "$stage" != installers ]]
  desktop="${ASTER_K_DESKTOP_SOURCE:-$desktop}"
  acp="$(python3 scripts/build-desktop-acp.py win32-x64 --pair "$3")"
elif [[ $# -gt 1 ]]; then
  echo "Usage: $0 [compile|package|all] [--k-pair DIRECTORY]" >&2
  exit 2
fi
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aster-win-cross.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# ring's Windows ARM64 build explicitly invokes clang, even when xwin
# configures clang-cl. Translate only its MSVC system header flag.
if [[ $arch == arm64 ]]; then
  export WINDOWS_CLANG="$(command -v clang)"
  cat > "$tmp/clang" <<'SHIM'
#!/bin/bash
args=()
for arg in "$@"; do
  if [[ "$arg" == /imsvc ]]; then arg=-isystem; fi
  args+=("$arg")
done
exec "$WINDOWS_CLANG" "${args[@]}"
SHIM
  chmod +x "$tmp/clang"
  export PATH="$tmp:$PATH"
fi

ensure_makensis() {
  # Homebrew NSIS 3.13 can crash expanding StrCase on Apple Silicon.
  cat > "$tmp/probe.nsi" <<'NSI'
!include StrFunc.nsh
${StrCase}
OutFile "probe.exe"
Section
SectionEnd
NSI
  if command -v makensis >/dev/null && (cd "$tmp" && makensis -V1 probe.nsi >/dev/null 2>&1); then
    return
  fi
  echo "A working native makensis with StrFunc.nsh is required" >&2
  return 1
}

compile() {
  test -s "$acp"
  mkdir -p "$engine"
  local source="$root/target/release/desktop-engine/asterdive-0.3.0.tar.gz"
  if [[ -f "$source" && ! -f "$engine/asterdive-0.3.0.tar.gz" ]]; then
    cp "$source" "$engine/"
  fi
  python3 "$engine_script" windows "$engine" --target "$target" --runner xwin
  if [[ $stage != installers ]]; then
    if [[ "$name" == Aster && "$repo" != "$root/apps/desktop" ]]; then
      (cd "$repo/apps/web" && npm run build)
    else
      pnpm --dir "$repo/apps/web" build
    fi
  fi
  test -s "$repo/apps/web/dist/index.html"
  local host="$root/target/desktop-host/win32-$arch/aster-desktop-host.exe"
  python3 scripts/build-desktop-host.py "win32-$arch" >/dev/null
  test -s "$host"
  python3 - "$acp" "$host" "$engine/asterdive.exe" "$repo/apps/web/dist" > "$tmp/config.json" <<'PY'
import json, pathlib, sys
files = {str(pathlib.Path(f).resolve(strict=True)): pathlib.Path(f).name for f in sys.argv[1:4]}
files[str(pathlib.Path(sys.argv[2]).with_name("kasr-desktop.exe").resolve(strict=True))] = "kasr-desktop.exe"
files[str(pathlib.Path(sys.argv[4]).resolve(strict=True))] = "web"
print(json.dumps({"bundle": {"resources": files}}))
PY
  (
    cd "$repo/apps/desktop"
    # tauri-build and cargo-xwin otherwise exclude both static and dynamic UCRT.
    RUSTFLAGS="-C force-unwind-tables=yes -C target-feature=+crt-static -C link-arg=/DEFAULTLIB:ucrt.lib" \
    CI=true pnpm dlx @tauri-apps/cli@2.12.6 build --ci --runner cargo-xwin \
      --target "$target" --bundles nsis --config "$tmp/config.json" -- --locked
  )
  test -s "$app_dir/$name.exe"
}

package() {
  local installer="$app_dir/bundle/nsis/${name}_${version}_${arch}-setup.exe"
  local unpack="$tmp/$name"
  test -s "$installer" || { echo "Missing $installer" >&2; exit 1; }
  7zz x -y "-o$unpack" "$installer" >/dev/null
  python3 scripts/check-desktop-windows-cross.py "$target" "$repo" "$unpack" "$acp" "$engine/asterdive.exe" "$app_dir/$name.exe" "$root/target/desktop-host/win32-$arch/aster-desktop-host.exe"
  if [[ $name == Aster ]]; then
    python3 scripts/check_desktop_office.py "$unpack/Aster.exe" "$repo/apps/web/dist"
  fi
  local out="${K_DESKTOP_DIST:-$root/dist/win32-$arch}"
  local file="$name-$version-windows-$arch-setup.exe"
  mkdir -p "$out"
  cp "$installer" "$out/$file"
  (cd "$out" && shasum -a 256 "$file" > "$file.sha256" && shasum -a 256 -c "$file.sha256")
}

client() (
  name=$1
  case "$name" in
    Aster)
      repo="$desktop"
      engine_script=scripts/prepare_desktop_engine.py
      ;;
    ToWork)
      repo="$root/apps/work"
      engine_script="$repo/scripts/prepare_desktop_engine.py"
      # Both Rust workspaces use the same crate names and versions.
      export CARGO_TARGET_DIR="$cache/towork"
      ;;
  esac
  app_dir="$CARGO_TARGET_DIR/$target/release"
  engine="$app_dir/desktop-engine"
  version="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$repo/apps/desktop/src-tauri/tauri.conf.json")"
  echo "Windows $arch $name $version"
  if [[ "$stage" != package ]]; then compile; fi
  if [[ "$stage" != compile ]]; then package; fi
)

case "$stage" in
  installers)
    python3 scripts/build-desktop-acp.py "win32-$arch"
    ensure_makensis
    client Aster
    client ToWork
    ;;
  compile|package|all)
    if [[ "$stage" != package ]]; then
      ensure_makensis
      if [[ $# -lt 2 ]]; then python3 scripts/build-desktop-acp.py "win32-$arch"; fi
    elif [[ $# -lt 2 ]]; then
      python3 scripts/build-desktop-acp.py "win32-$arch" --verify
    fi
    client Aster
    ;;
  *) echo "Unknown stage: $stage" >&2; exit 2 ;;
esac
