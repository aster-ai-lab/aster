#!/usr/bin/env python3
"""Verify the KOffice frontend chunk and staged/bundled KOffice runtime assets."""

import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DIST = ROOT / "apps/desktop/apps/web/dist"
REQUIRED_WEB = (
    "index.html",
    "assets/OfficeEditor-*.js",
)
REQUIRED_KOFFICE = (
    "bin/koffice",
    "bin/koffice-cli",
    "bin/koffice-sdk-mcp",
    "bin/koffice-bridge",
    "lib/libkoffice.dylib",
    "assets/fonts/noto-sans-regular.ttf",
    "assets/fonts/noto-sans-hans-regular.otf",
)


def _packaged_web(target: Path) -> Path | None:
    if target.is_dir():
        return target
    has_host = any(target.with_name(name).is_file() for name in ("aster-desktop-host", "aster-desktop-host.exe"))
    if not has_host:
        return None
    for candidate in (target.parent.parent / "Resources/web", target.parent / "web"):
        if candidate.is_dir():
            return candidate
    return None


def _packaged_koffice(target: Path) -> Path | None:
    for candidate in (target.parent.parent / "Resources/koffice", target.parent / "koffice", ROOT / "target/koffice"):
        if candidate.is_dir():
            return candidate
    return None


def check(binary: Path, dist: Path = DIST, _build: Path | None = None) -> None:
    web_dir = _packaged_web(binary) or dist
    for pattern in REQUIRED_WEB:
        matches = list(dist.glob(pattern))
        if len(matches) != 1:
            raise SystemExit(f"Expected one {pattern} in {dist}, found {len(matches)}")
        path = matches[0]
        data = path.read_bytes()
        rel = path.relative_to(dist).as_posix()
        packaged = web_dir / rel
        if not data or not packaged.is_file() or packaged.read_bytes() != data:
            raise SystemExit(f"Missing or stale packaged resource: {rel}")

    koffice_dir = _packaged_koffice(binary)
    if koffice_dir is not None:
        for rel in REQUIRED_KOFFICE:
            item = koffice_dir / rel
            if not item.is_file() or item.stat().st_size == 0:
                raise SystemExit(f"Missing or empty KOffice runtime asset: {item}")
            if rel.startswith("bin/") and not os.access(item, os.X_OK):
                raise SystemExit(f"KOffice binary is not executable: {item}")
        print(f"Verified {len(REQUIRED_WEB)} web + {len(REQUIRED_KOFFICE)} KOffice resources in {web_dir} & {koffice_dir}")
    else:
        print(f"Verified {len(REQUIRED_WEB)} KOffice web resources in {web_dir}")


if __name__ == "__main__":
    check(
        Path(sys.argv[1]),
        Path(sys.argv[2]) if len(sys.argv) > 2 else DIST,
        Path(sys.argv[3]) if len(sys.argv) > 3 else None,
    )
