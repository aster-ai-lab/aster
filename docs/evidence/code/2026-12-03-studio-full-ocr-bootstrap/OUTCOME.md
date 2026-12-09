# Full macOS Desktop OCR bootstrap

The default full host package required two OCR directories that the Desktop release workflow never populated. The OCR package producer also wrote to the `plugins/operations/aster/aster-ocr` catalog path, while the full host copied from `plugins/aster/aster-ocr`.

The full host now stages verified PP-OCRv6 model inputs and the PaddleOCR and ONNX Runtime license files when both local overrides are absent. The provider model revisions are immutable and all four model files match the hashes already enforced by the OCR package producer. The ONNX Runtime 1.25.1 wheel supplies the license and third-party notices omitted by the npm distribution. The wheel is read as an archive for those two files. The explicit model and notice directory pair remains available for offline builds.

## Verification

Fetched all six pinned inputs from their upstream locations and verified byte sizes and SHA-256 digests. Large downloads used parallel byte ranges on this host. The staging command used the verified local cache, the same path an incremental production build uses. The hermetic staging test exercised fetching, refusing a missing license member and retaining existing staged output on failure.

On macOS 27.2.1 ARM64, `aster-use-ocr` from a locally sealed full app initially failed to load its packaged ONNX Runtime library. Both were signed ad-hoc with hardened runtime enabled and had no Team ID. A small real `dlopen` regression reproduced the failure. The resource signing step now matches the outer app's local ad-hoc mode. The Developer ID path still uses hardened runtime and a timestamp. The same native test passed after the change.

Resumed the production packaging sequence from the retained source-built 0.2.5 host and embedded renderer. The native packager generated three AIX components, the AIX archive verifier passed, the copied application passed strict code-signature checks, and the final ZIP passed the delivery archive verifier. All 19 files listed in the document manifest and all ten tested OCR members matched the final archive. Packaged PDFium read ten characters from the one-page PDF. Packaged OCR recognized `ASTER OCR BOOTSTRAP 498` in the synthetic PNG from an empty profile. [Archive, native runtime and upstream input results](desktop-full-ocr-bootstrap.json)

```sh
python3 -B -m unittest apps/studio/scripts/tests/studio_delivery_test.py apps/studio/scripts/tests/studio_product_test.py apps/studio/scripts/tests/test_document_assets.py apps/studio/scripts/tests/test_ocr_bootstrap_assets.py tests/desktop_channel_manifest.py tests/release_governance.py tests/runtime_component_locks.py
bash -n apps/studio/scripts/package-host.sh
```

The packaging and release suites passed all 82 tests. The native packaging inputs and outputs are under `target/issue-scratch/desktop-full-ocr-bootstrap.g1nOyMQB/`.

## Explicitly not claimed

The repack used a retained native host and renderer. It was locally ad-hoc signed. A complete hosted build, notarization of these new bytes, native Finder delivery and public Desktop release are outside this result. The Windows installer was outside this packaging change.
