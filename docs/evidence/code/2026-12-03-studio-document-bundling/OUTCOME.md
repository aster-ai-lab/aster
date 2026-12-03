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

## Explicitly not claimed

The macOS GUI check covers the fresh development bundle. Native Windows/Linux packaging, a signed and notarized release installer, and actual anonymous Office/OCR installation require separate evidence. The earlier native helper was used only for the legacy AIX build and pin-reuse fixtures.
