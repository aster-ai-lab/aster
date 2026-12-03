# Studio bundled document delivery

The deferred macOS ARM64 fixture ran the production staging, sealing, ZIP creation, and archive verifier. The delivery seal and ZIP contained exactly five document members. Each archive member matched the staged bytes and the SHA-256 recorded in the delivery seal.

- `Contents/Resources/document/libpdfium.dylib`
- `Contents/Resources/document/NotoSansHans-Regular.otf`
- `Contents/Resources/document/licenses/font-LICENSE`
- `Contents/Resources/document/licenses/pdfium/LICENSE` when supplied by the PDFium distribution
- `Contents/Resources/document/manifest.json`

The ZIP contained no Office companion or OCR payload. Its `runtime-components.json` retained the full document, Office, and OCR compatibility pins unchanged from the checked-in macOS ARM64 lock. The qualifier rejected a missing document pin before launching a registry subprocess. The simulated Registry transport accepted inspect, plan, apply, and installed-extension checks for only Office and OCR.

Separate negative fixtures removed the PDFium library, CJK font, font license, and asset manifest one at a time. Each omission stopped resource signing and delivery sealing. The archive verifier also rejected a ZIP missing PDFium when its delivery seal had been edited to omit the same entry.

## Verification

Executed from the repository root on macOS 27.2.1 (26B131), ARM64.

```sh
python3 -B -m unittest -v apps/studio/scripts/tests/test_document_assets.py apps/studio/scripts/tests/studio_product_test.py apps/studio/scripts/tests/studio_delivery_test.py apps/studio/scripts/tests/test_runtime_registry.py apps/studio/scripts/tests/runtime_registry_test.py apps/studio/scripts/tests/test_bundled_registry_root.py
python3 -B -m unittest -v tests/runtime_component_locks.py tests/release_governance.py tests/desktop_channel_manifest.py
python3 -B -m unittest -v apps/studio/scripts/test_runtime_components_defer.py
git diff --check -- docs/release-governance.md
git -C apps/studio diff --check -- scripts/test_runtime_components_defer.py scripts/tests/test_document_assets.py scripts/tests/test_runtime_registry.py scripts/verify_runtime_registry.py
```

- All 54 Desktop packaging and registry tests passed. [Desktop checks](python-desktop-contracts.log)
- All 33 repository lock, governance and desktop channel tests passed. [Release checks](python-release-contracts.log)
- All six legacy component fixtures passed. These used the existing native `target/release/aster-use` 0.3.4, linked into an isolated temporary target with temporary data and config paths. [Native helper fixture checks](python-legacy-aster-use-fixture.log)
- Both scoped diff whitespace checks passed.

## Fresh macOS launch and document extraction

From `apps/studio`, ran `STUDIO_RENDERER_DIST=.studio/dist/issues-document-20261203 node scripts/e2e-fresh-build.mjs --build`. The script ran `just build-studio aster` from the repository root and built the rsbuild renderer again with the current sources. The matching rsbuild preview bound to localhost, and the new native binary launched with isolated home and Studio paths and an explicit preview URL. The fresh native and renderer hashes and the two checkout base commits are in the build stamp. [Build stamp](fresh-build-stamp.json)

In a separate clean profile before the change, the setup window downloaded the document component. After the change, an isolated first start showed the workbench directly. The generated app contained PDFium, the CJK font, the font license and the asset manifest, and the clean profile had no document AIX cache file. [Before](before-startup.png) [After](bundled-cold-start.png) [Accessibility tree](bundled-cold-start.ax.json) [Bundle SHA-256](fresh-bundle.sha256)

The production `LocalDocuments::extract` path used the new app's bundled PDFium on the two-page fixture and reported a text layer for both pages using an empty profile without an OCR plugin. The actual bundled native library separately returned 29 text characters from each page. The four focused Rust manifest, resource and install checks and the 20 dependency settings renderer tests also passed. [Extraction test](native-pdf-extract.log) [Native component checks](native-component-checks.log) [PDFium results](native-pdfium.json)

## Notarized Desktop 0.2.5 candidate

Built the matching Rust host and production renderer from clean parent commit `bedbeb9e42654cf555d83411e05fcdc06457c8c9` and Studio commit `db3ab59f662375e0feccf800d5c5fadfa282dfd1`. From that checkout's `apps/studio`, ran `pnpm package:host` with `ASTER_TENANT_SLUG=aster`, `ASTER_DEFER_RUNTIME_COMPONENTS=1` and the local `towork-notary` profile. The package run performed the fresh anonymous installs of the pinned Office and OCR components. Then ran `pnpm package:dmg <signed Aster.app>` with the same signing identity and profile. Apple accepted the app under submission `28c68afa-8526-4503-99c9-dade6021bdb6` and its DMG under submission `80027b8a-f131-4726-ad1e-e3bcb3e4cd54`.

The app and DMG passed stapler and Gatekeeper. The updater ZIP passed `studio_delivery.py verify-archive <ZIP> 0.2.5 aster`. The DMG mounted read-only with `diskutil image attach`, its enclosed app passed `codesign --verify --deep --strict`, and the expected PDFium, CJK font, asset manifest and licenses were present. [Archive checks and SHA-256](sealed-artifacts.log) · [Mounted package members](sealed-dmg-members.log)

Launched `<signed bundle>/Contents/MacOS/Studio` with a new external-disk `HOME` and `ASTER_HOME` and instance `sealed-025-acceptance`. Its process opened the Aster workbench using the embedded renderer. The startup window displayed no component installer, and the clean profile contained no AIX file. [Native cold start](sealed-cold-start.png) · [Accessibility tree](sealed-cold-start.ax.json)

## Explicitly not claimed

The earlier native helper was used only for the legacy AIX build and pin-reuse fixtures. The notarized Mac package is a local candidate. Public Desktop distribution and native Linux package validation remain open.
