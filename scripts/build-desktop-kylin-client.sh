#!/usr/bin/env bash
# Build Desktop's browser client on a Linux x86_64 builder for Kylin V10.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] || {
  echo "Use a Linux x86_64 builder" >&2
  exit 1
}
target=x86_64-unknown-linux-musl
bun install --no-save --filter @aster-ai-lab/office
(cd packages/office && OFFICE_KERNEL_REQUIRED=1 bun run build)
pnpm --dir apps/desktop/apps/web install --frozen-lockfile
pnpm --dir apps/desktop/apps/web build
test -s apps/desktop/apps/web/dist/index.html
(
  cd apps/desktop
  cargo zigbuild --locked --release \
    --target "$target" -p aster-cli --bin aster-client \
    --features claude,codex,acp,antigravity-store
  binary="${CARGO_TARGET_DIR:-target}/$target/release/aster-client"
  python3 ../../scripts/check_desktop_office.py "$binary"
  python3 ../../tests/desktop_kylin_client.py "$binary" apps/web/dist
  sha256sum "$binary"
)
