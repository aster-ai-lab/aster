#!/usr/bin/env python3
"""Verify the Office resources embedded by Desktop's aster-core/build.rs."""

import mmap
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DIST = ROOT / "apps/desktop/apps/web/dist"
KERNEL = ROOT / "packages/office/generated/office-kernel.wasm"
REQUIRED = (
    "index.html",
    "assets/OfficeEditor-*.js",
    "assets/OfficeEditor-*.css",
    "assets/*work-docx-import-*.js",
    "assets/*work-docx-export-*.js",
    "assets/*work-docx-text-patch-*.js",
    "assets/*work-spreadsheet-file-export-*.js",
    "assets/*work-pptx-import-*.js",
    "assets/*work-pptx-export-*.js",
    "assets/*work-pptx-text-patch-*.js",
    "assets/pptxgen.bundle-*.js",
    "assets/office-kernel-*.wasm",
    "assets/office-kernel.worker-*.js",
    "assets/work-document-import.worker-*.js",
    "assets/work-spreadsheet-import.worker-*.js",
    "assets/work-spreadsheet-package-scan.worker-*.js",
    "assets/noto-sans-regular-*.ttf",
    "assets/noto-sans-hans-regular-*.otf",
    "assets/noto-naskh-arabic-regular-*.ttf",
    "assets/noto-sans-hebrew-regular-*.ttf",
)


def check(binary):
    # The host embeds both the relative URL and uncompressed resource bytes.
    with binary.open("rb") as handle, mmap.mmap(handle.fileno(), 0, access=mmap.ACCESS_READ) as image:
        for pattern in REQUIRED:
            matches = list(DIST.glob(pattern))
            if len(matches) != 1:
                raise SystemExit(f"Expected one {pattern}, found {len(matches)}")
            path = matches[0]
            data = path.read_bytes()
            if path.suffix == ".wasm" and data != KERNEL.read_bytes():
                raise SystemExit("Office kernel differs from the workspace build")
            url = path.relative_to(DIST).as_posix()
            if not data or image.find(url.encode("utf-8")) < 0 or image.find(data) < 0:
                raise SystemExit(f"Missing or stale embedded resource: {url}")
    print(f"Verified {len(REQUIRED)} embedded Office resources in {binary.name}")


if __name__ == "__main__":
    check(Path(sys.argv[1]))
