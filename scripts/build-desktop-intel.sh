#!/bin/bash
# Package both clients with the same Intel ACP on the local Apple Silicon signing host.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
target=x86_64-apple-darwin
python3 scripts/build-desktop-acp.py darwin-x64
acp="$root/target/desktop-acp/darwin-x64/aster-acp"
test "$(lipo -archs "$acp")" = x86_64
build_id=$("$acp" --build-id)
[[ "$build_id" == "aster-cli-pair-v1:"*":$target" ]]
python3 scripts/build-desktop-host.py darwin-x64
host="$root/target/desktop-host/darwin-x64/aster-desktop-host"
test "$(lipo -archs "$host")" = x86_64
for product in desktop work; do
  (
    cd "$root/apps/$product"
    app_name=$(plutil -extract productName raw apps/desktop/src-tauri/tauri.conf.json)
    engine="$PWD/target/$target/release/desktop-engine"
    if [[ "$product" == work ]]; then
      python3 scripts/check-desktop-catalog.py "$acp"
      python3 scripts/prepare_desktop_engine.py macos "$engine" --target "$target"
    else
      (cd "$root" && python3 scripts/prepare_desktop_engine.py macos "$engine" --target "$target")
    fi
    # Intel cargo binaries lack the ad hoc signatures Tauri requires on nested executables.
    cp "$acp" "$engine/aster-acp"
    cp "$host" "$engine/aster-desktop-host"
    cp "$(dirname "$host")/kasr-desktop" "$engine/kasr-desktop"
    for helper in aster-acp aster-desktop-host kasr-desktop asterdive; do
      codesign --force --sign - "$engine/$helper"
    done
    pnpm --dir apps/web build
    config=$(python3 - "$engine/aster-acp" "$engine/aster-desktop-host" "$engine/asterdive" "$PWD/apps/web/dist" <<'PY'
import json, sys
print(json.dumps({"bundle": {"macOS": {"files": {
    "MacOS/aster-acp": sys.argv[1], "MacOS/aster-desktop-host": sys.argv[2],
    "MacOS/kasr-desktop": sys.argv[2].replace("aster-desktop-host", "kasr-desktop"),
    "MacOS/asterdive": sys.argv[3], "Resources/web": sys.argv[4]
}}}}))
PY
)
    (cd apps/desktop && CI=true pnpm dlx @tauri-apps/cli@2.12.6 build --ci --target "$target" --bundles app --config "$config" -- --locked)
    contents="target/$target/release/bundle/macos/$app_name.app/Contents"
    for exe in "$app_name" aster-acp aster-desktop-host kasr-desktop asterdive; do
      test "$(lipo -archs "$contents/MacOS/$exe")" = x86_64
    done
    test -s "$contents/Resources/web/index.html"
    test "$("$contents/MacOS/aster-acp" --build-id)" = "$build_id"
    if [[ "$product" == work ]]; then
      cmp apps/desktop/src-tauri/towork.acl "$contents/Resources/towork.acl"
    else
      test -s "$contents/Resources/Assets.car"
      python3 "$root/scripts/check_desktop_office.py" "$contents/MacOS/Aster"
    fi
  )
done
