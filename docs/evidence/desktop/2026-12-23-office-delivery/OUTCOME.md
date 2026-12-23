# Verified Office file delivery

The baseline browser run generated and read back three Office files via the native ACP companion. No delivery cards or workspace were visible. The server sent a completed edit tool call with the exact title `office_file`, a null tool name and structured output carrying the validation flag, relative artifact path, kind and stored byte count.

The timeline now lists each distinct validated Office path once per turn in creation order. The latest validated publication for a repeated path supplies its metadata. An ordinary chat mention cannot create a delivery. The first successfully published file is opened only on successful turn completion when a live write was observed in the visible, local built-in conversation. An intervening manual drawer choice cancels that automatic action. File opens and downloads use the existing workspace APIs and address the current file on disk.

## Verification

macOS arm64, production Vite bundles in separate temporary directories, headless Chromium, local debug clients and ACP from this checkout. The [browser driver](browser.py) reuses the [shared Office fixture](../2026-12-23-e2e-office/office_e2e.py) and isolated loopback provider. The parent task built the local debug clients with `cargo build --locked -p aster-cli --all-features --bin aster-client` inside each client checkout and the ACP companion with `cargo build --locked -p aster-acp --bin aster-acp` from the root.

```sh
set -e
d=$(mktemp -d)
export PLAYWRIGHT_BROWSERS_PATH="$PWD/target/k-dev/pw-browsers"
for app in desktop work; do
  (
    cd "apps/$app/apps/web"
    pnpm test src/lib/officeDelivery.test.ts
    pnpm check:i18n
    pnpm typecheck
    ./node_modules/.bin/vite build --outDir "$d/final-$app"
  )
  OFFICE_TEST_APP="$app" OFFICE_CHAT_LINKS=1 OFFICE_RENDERER_DIST="$d/final-$app" \
    target/k-dev/web-driver/bin/python -B docs/evidence/desktop/2026-12-23-office-delivery/browser.py
  git -C "apps/$app" diff --check
done
just desktop-shared-check
```

- Both clients passed four focused tests each, type checking, translation checks (1,496 keys each in eight languages) and production builds. An initial type check ran during Office declaration regeneration and failed on the missing declarations. Both passed with the completed Office build.
- Four browser scenarios passed. Each app verified three ordered cards with worksheet and slide counts, automatic opening of the first workbook, a byte-identical download with a Chinese filename containing a space, presentation opening from its card, and three persisted cards after reload without reopening the drawer. In the second scenario for each app, manually opening and collapsing the workspace during generation prevented automatic reopening when all three files arrived.
- Both client diffs passed whitespace review. The shared check passed for 63 files and both product identities at the time of this run.

## Explicitly not claimed

These scenarios use a scripted provider. They do not establish commercial model output quality, native save-dialog behavior, or support for unstructured shell-generated files. Download reads the current workspace file, including any subsequent saves. This run did not test packaged installers.
