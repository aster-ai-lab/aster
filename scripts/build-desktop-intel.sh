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
bun install --no-save --filter @aster-ai-lab/office
(cd packages/office && OFFICE_KERNEL_REQUIRED=1 bun run build)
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
    for helper in aster-acp asterdive; do
      codesign --force --sign - "$engine/$helper"
    done
    config=$(python3 - "$engine/aster-acp" "$engine/asterdive" <<'PY'
import json, sys
print(json.dumps({"bundle": {"macOS": {"files": {
    "MacOS/aster-acp": sys.argv[1], "MacOS/asterdive": sys.argv[2]
}}}}))
PY
)
    pnpm --dir apps/web build
    (cd apps/desktop && CI=true pnpm dlx @tauri-apps/cli@2.12.6 build --ci --target "$target" --bundles app --config "$config" -- --locked)
    contents="target/$target/release/bundle/macos/$app_name.app/Contents"
    for exe in "$app_name" aster-acp asterdive; do
      test "$(lipo -archs "$contents/MacOS/$exe")" = x86_64
    done
    test "$("$contents/MacOS/aster-acp" --build-id)" = "$build_id"
    if [[ "$product" == work ]]; then
      cmp apps/desktop/src-tauri/towork.acl "$contents/Resources/towork.acl"
    else
      test -s "$contents/Resources/Assets.car"
      python3 "$root/scripts/check_desktop_office.py" "$contents/MacOS/Aster"
    fi
  )
done
