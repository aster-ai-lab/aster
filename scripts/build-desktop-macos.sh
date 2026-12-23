#!/bin/bash
# Build the public macOS application from the pinned Desktop and parent checkouts.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || { echo "Expected an Apple Silicon Mac" >&2; exit 1; }
# The default ACP features include the embedding weights. No CLI data directory is installed.
cargo build --locked --release -p aster-acp --bin aster-acp
acp=${CARGO_TARGET_DIR:-$root/target}/release/aster-acp
test -x "$acp"
engine_dir="$(dirname "$acp")/desktop-engine"
python3 scripts/prepare_desktop_engine.py macos "$engine_dir"
config=$(python3 - "$acp" "$engine_dir/asterdive" <<'PY'
import json, pathlib, sys
files = {"MacOS/aster-acp": str(pathlib.Path(sys.argv[1]).resolve(strict=True))}
files["MacOS/asterdive"] = str(pathlib.Path(sys.argv[2]).resolve(strict=True))
print(json.dumps({"bundle": {"macOS": {"files": files}}}))
PY
)
bun install --no-save --filter @aster-ai-lab/office
(cd packages/office && OFFICE_KERNEL_REQUIRED=1 bun run build)
pnpm --dir apps/desktop/apps/web build
(
  cd apps/desktop/apps/desktop
  CI=true pnpm dlx @tauri-apps/cli@2.12.6 build --ci --bundles app --config "$config" -- --locked
)
contents=${CARGO_TARGET_DIR:-$root/apps/desktop/target}/release/bundle/macos/Aster.app/Contents
for binary in Aster aster-acp asterdive; do
  test -x "$contents/MacOS/$binary"
  test "$(lipo -archs "$contents/MacOS/$binary")" = arm64
done
python3 scripts/check_desktop_office.py "$contents/MacOS/Aster"
test -s "$contents/Resources/Assets.car"
# The 1024px fallback can be blank even when the app icon renders correctly in Finder.
icons=$(mktemp -d)
trap 'rm -rf "$icons"' EXIT
iconutil -c iconset "$contents/Resources/icon.icns" -o "$icons/App.iconset"
sips -s format bmp apps/desktop/apps/desktop/icon.png --out "$icons/source.bmp" >/dev/null
sips -s format bmp "$icons/App.iconset/icon_512x512@2x.png" --out "$icons/bundled.bmp" >/dev/null
cmp "$icons/source.bmp" "$icons/bundled.bmp"
"$contents/MacOS/aster-acp" --version
test "$("$contents/MacOS/aster-acp" --build-id)" = "$("$acp" --build-id)"
