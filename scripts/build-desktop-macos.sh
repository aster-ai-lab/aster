#!/bin/bash
# Build the public macOS application from the pinned Desktop and parent checkouts.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
desktop="$root/apps/desktop"
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || { echo "Expected an Apple Silicon Mac" >&2; exit 1; }
# The desktop bundles only ACP, so its embedding weights must be built in.
if [[ $# == 0 ]]; then
  python3 scripts/build-desktop-acp.py darwin-arm64
  acp="$root/target/desktop-acp/darwin-arm64/aster-acp"
elif [[ $# == 2 && $1 == --k-pair ]]; then
  desktop="${ASTER_K_DESKTOP_SOURCE:-$desktop}"
  acp=$(python3 scripts/build-desktop-acp.py darwin-arm64 --pair "$2")
else
  echo "Usage: $0 [--k-pair DIRECTORY]" >&2
  exit 2
fi
test -x "$acp"
python3 scripts/build-desktop-host.py darwin-arm64
host="$root/target/desktop-host/darwin-arm64/aster-desktop-host"
test -x "$host"
engine_dir="${CARGO_TARGET_DIR:-$root/target}/release/desktop-engine"
python3 scripts/prepare_desktop_engine.py macos "$engine_dir"
: "${ASTER_KOFFICE_ROOT:?Set ASTER_KOFFICE_ROOT to the KOffice source checkout}"
python3 scripts/build-koffice.py --koffice-root "$ASTER_KOFFICE_ROOT"
koffice_dir="$root/target/koffice"
if [[ "$desktop" == "$root/apps/desktop" ]]; then
  pnpm --dir "$desktop/apps/web" build
else
  (cd "$desktop/apps/web" && npm run build)
fi
config=$(python3 - "$acp" "$engine_dir/asterdive" "$host" "$desktop/apps/web/dist" "$koffice_dir" <<'PY'
import json, pathlib, sys
files = {"MacOS/aster-acp": str(pathlib.Path(sys.argv[1]).resolve(strict=True)),
         "MacOS/aster-desktop-host": str(pathlib.Path(sys.argv[3]).resolve(strict=True)),
         "MacOS/kasr-desktop": str(pathlib.Path(sys.argv[3]).with_name("kasr-desktop").resolve(strict=True)),
         "MacOS/asterdive": str(pathlib.Path(sys.argv[2]).resolve(strict=True)),
         "Resources/web": str(pathlib.Path(sys.argv[4]).resolve(strict=True)),
         "Resources/koffice": str(pathlib.Path(sys.argv[5]).resolve(strict=True))}
print(json.dumps({"bundle": {"macOS": {"files": files}}}))
PY
)
(
  cd "$desktop/apps/desktop"
  CI=true pnpm dlx @tauri-apps/cli@2.12.6 build --ci --bundles app --config "$config" -- --locked
)
contents=${CARGO_TARGET_DIR:-$root/apps/desktop/target}/release/bundle/macos/Aster.app/Contents
for binary in Aster aster-acp aster-desktop-host kasr-desktop asterdive; do
  test -x "$contents/MacOS/$binary"
  test "$(lipo -archs "$contents/MacOS/$binary")" = arm64
done
test -s "$contents/Resources/web/index.html"
python3 scripts/check_desktop_office.py "$contents/MacOS/Aster" "$desktop/apps/web/dist"
test -s "$contents/Resources/Assets.car"
# The 1024px fallback can be blank even when the app icon renders correctly in Finder.
icons=$(mktemp -d)
trap 'rm -rf "$icons"' EXIT
iconutil -c iconset "$contents/Resources/icon.icns" -o "$icons/App.iconset"
sips -s format bmp "$desktop/apps/desktop/icon.png" --out "$icons/source.bmp" >/dev/null
sips -s format bmp "$icons/App.iconset/icon_512x512@2x.png" --out "$icons/bundled.bmp" >/dev/null
cmp "$icons/source.bmp" "$icons/bundled.bmp"
"$contents/MacOS/aster-acp" --version
cmp "$acp" "$contents/MacOS/aster-acp"
test "$("$contents/MacOS/aster-acp" --build-id)" = "$("$acp" --build-id)"
