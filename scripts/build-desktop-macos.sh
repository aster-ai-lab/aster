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
config=$(python3 - "$acp" <<'PY'
import json, pathlib, sys
files = {"MacOS/aster-acp": str(pathlib.Path(sys.argv[1]).resolve(strict=True))}
print(json.dumps({"bundle": {"macOS": {"files": files}}}))
PY
)
pnpm --dir apps/desktop/apps/web build
(
  cd apps/desktop/apps/desktop
  CI=true pnpm dlx @tauri-apps/cli@2.12.6 build --ci --bundles app --config "$config" -- --locked
)
contents=${CARGO_TARGET_DIR:-$root/apps/desktop/target}/release/bundle/macos/Aster.app/Contents
for binary in Aster aster-acp; do
  test -x "$contents/MacOS/$binary"
  test "$(lipo -archs "$contents/MacOS/$binary")" = arm64
done
test -s "$contents/Resources/Assets.car"
test -s "$contents/Resources/icon.icns"
"$contents/MacOS/aster-acp" --version
