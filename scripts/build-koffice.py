#!/usr/bin/env python3
"""External-linked KOffice staging & bridge build script for Aster.

Reads KOffice binaries, libkoffice SDK, and font assets from the external KOffice
repository selected by an explicit argument or environment variable, builds the isolated
C11 `koffice-bridge` binary against `koffice.h` + `libkoffice.dylib`, stages the
complete KOffice runtime under `target/koffice/`, and optionally runs an end-to-end
smoke check covering open, PNG render, edit, undo, AI proposal, and export.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BRIDGE_SRC = ROOT / "scripts" / "koffice_bridge.c"
STAGE_DIR = ROOT / "target" / "koffice"


def resolve_koffice_root(explicit: str | None) -> Path:
    candidates = [
        Path(explicit) if explicit else None,
        Path(os.environ["ASTER_KOFFICE_ROOT"]) if os.environ.get("ASTER_KOFFICE_ROOT") else None,
        Path(os.environ["KOFFICE_ROOT"]) if os.environ.get("KOFFICE_ROOT") else None,
    ]
    for candidate in candidates:
        if candidate and (candidate / "k.kcl").is_file() and (candidate / "sdk" / "include" / "koffice.h").is_file():
            return candidate.resolve()
    raise SystemExit(
        "KOffice source repository not found. Set ASTER_KOFFICE_ROOT (or KOFFICE_ROOT) "
        "or pass --koffice-root."
    )


def ensure_koffice_artifacts(koffice_root: Path, rebuild: bool) -> None:
    bin_dir = koffice_root / "target" / "bin"
    sdk_dir = koffice_root / "target" / "sdk" / "koffice"
    needed = [
        bin_dir / "koffice",
        bin_dir / "koffice-cli",
        sdk_dir / "bin" / "koffice-sdk-mcp",
        sdk_dir / "lib" / "libkoffice.dylib",
        sdk_dir / "include" / "koffice.h",
    ]
    if not rebuild and all(p.is_file() for p in needed):
        return
    just = shutil.which("just")
    if not just:
        raise SystemExit("`just` is required to build KOffice artifacts from source.")
    subprocess.run([just, "build", "sdk-build"], cwd=koffice_root, check=True)
    missing = [str(p) for p in needed if not p.is_file()]
    if missing:
        raise SystemExit(f"KOffice build did not produce required artifacts: {missing}")


def copy_exec(src: Path, dst: Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = dst.with_name(dst.name + ".tmp")
    shutil.copy2(src, tmp)
    tmp.chmod(0o755)
    os.replace(tmp, dst)


def stage(koffice_root: Path, out_dir: Path, rebuild: bool) -> Path:
    ensure_koffice_artifacts(koffice_root, rebuild=rebuild)
    bin_src = koffice_root / "target" / "bin"
    sdk_src = koffice_root / "target" / "sdk" / "koffice"

    out_bin = out_dir / "bin"
    out_lib = out_dir / "lib"
    out_fonts = out_dir / "assets" / "fonts"
    out_bin.mkdir(parents=True, exist_ok=True)
    out_lib.mkdir(parents=True, exist_ok=True)
    out_fonts.mkdir(parents=True, exist_ok=True)

    copy_exec(bin_src / "koffice", out_bin / "koffice")
    copy_exec(bin_src / "koffice-cli", out_bin / "koffice-cli")
    copy_exec(sdk_src / "bin" / "koffice-sdk-mcp", out_bin / "koffice-sdk-mcp")
    copy_exec(sdk_src / "lib" / "libkoffice.dylib", out_lib / "libkoffice.dylib")

    fonts_src = sdk_src / "assets" / "fonts"
    for font_file in sorted(fonts_src.iterdir()):
        if font_file.is_file():
            shutil.copy2(font_file, out_fonts / font_file.name)

    # Compile koffice-bridge against the staged libkoffice.dylib using relative rpath.
    bridge_out = out_bin / "koffice-bridge"
    cc = shutil.which("clang") or shutil.which("cc")
    if not cc:
        raise SystemExit("C compiler (clang/cc) is required to build koffice-bridge.")
    with tempfile.TemporaryDirectory(dir=out_bin) as tmp_dir:
        bridge_tmp = Path(tmp_dir) / "koffice-bridge"
        subprocess.run(
            [
                cc,
                "-std=c11",
                "-O2",
                "-Wall",
                "-Wextra",
                f"-I{sdk_src / 'include'}",
                str(BRIDGE_SRC),
                f"-L{out_lib}",
                "-lkoffice",
                "-lz",
                "-Wl,-rpath,@loader_path/../lib",
                "-o",
                str(bridge_tmp),
            ],
            cwd=ROOT,
            check=True,
        )
        bridge_tmp.chmod(0o755)
        os.replace(bridge_tmp, bridge_out)

    manifest = {
        "schema": "aster.koffice.stage.v1",
        "sourceRoot": str(koffice_root),
        "binaries": ["bin/koffice", "bin/koffice-cli", "bin/koffice-sdk-mcp", "bin/koffice-bridge"],
        "libraries": ["lib/libkoffice.dylib"],
        "fonts": sorted(p.name for p in out_fonts.iterdir() if p.is_file()),
    }
    (out_dir / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    return out_dir


def smoke(koffice_root: Path, stage_dir: Path) -> None:
    bridge = stage_dir / "bin" / "koffice-bridge"
    fonts = stage_dir / "assets" / "fonts"
    fixtures = {
        "docx": koffice_root / "verification" / "fixtures" / "docx" / "doc_01.docx",
        "xlsx": koffice_root / "verification" / "fixtures" / "xlsx" / "sheet_01.xlsx",
        "pptx": koffice_root / "verification" / "fixtures" / "pptx" / "deck_01.pptx",
        "md": koffice_root / "verification" / "fixtures" / "md" / "note_01.md",
    }
    proc = subprocess.Popen(
        [str(bridge), str(fonts)],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    assert proc.stdin and proc.stdout

    def call(payload: dict) -> dict:
        proc.stdin.write(json.dumps(payload, separators=(",", ":")) + "\n")
        proc.stdin.flush()
        line = proc.stdout.readline()
        if not line:
            err = proc.stderr.read() if proc.stderr else ""
            raise RuntimeError(f"koffice-bridge exited prematurely: {err}")
        return json.loads(line)

    try:
        ping = call({"op": "ping"})
        assert ping.get("ok") and ping.get("abiVersion") == 1, ping

        with tempfile.TemporaryDirectory(prefix="koffice-bridge-smoke-") as tmp:
            tmp_dir = Path(tmp)
            # 1. DOCX open + render PNG + execute + undo + AI propose/approve + export
            opened = call({
                "op": "open", "kind": "docx", "filePath": str(fixtures["docx"]),
                "width": 800, "height": 540, "dark": True, "english": False,
            })
            assert opened.get("ok"), opened
            sid, eid = opened["session"], opened["editor"]
            png_path = tmp_dir / "docx.png"
            rendered = call({"op": "render", "editor": eid, "width": 800, "height": 540, "outPath": str(png_path)})
            assert rendered.get("ok") and png_path.read_bytes()[:8] == b"\x89PNG\r\n\x1a\n", rendered
            edited = call({
                "op": "execute", "session": sid, "editor": eid, "expected": 0,
                "command": {"action": "type_text", "text": "KOffice bridge smoke paragraph"},
            })
            assert edited.get("ok") and edited["revision"] == 1 and edited["dirty"] is True, edited
            undone = call({"op": "undo", "session": sid, "editor": eid, "expected": 1})
            assert undone.get("ok") and undone["revision"] == 2, undone
            prop = call({
                "op": "propose", "session": sid, "expected": 2, "actor": "aster-smoke",
                "commands": [{"action": "type_text", "text": "Approved AI clause"}],
            })
            assert prop.get("ok") and prop["proposal"] > 0, prop
            decided = call({"op": "decide", "session": sid, "editor": eid, "proposal": prop["proposal"], "approve": True})
            assert decided.get("ok") and decided["revision"] == 3, decided
            export_path = tmp_dir / "out.docx"
            exported = call({"op": "export", "session": sid, "expected": 3, "outPath": str(export_path)})
            assert exported.get("ok") and export_path.stat().st_size > 1000, exported
            acked = call({"op": "ackSave", "session": sid, "editor": eid, "expected": 3})
            assert acked.get("ok") and acked["dirty"] is False, acked
            assert call({"op": "close", "session": sid, "editor": eid, "discard": True}).get("ok")

            # 2. XLSX open + render + pointer + formula
            xopen = call({
                "op": "open", "kind": "xlsx", "filePath": str(fixtures["xlsx"]),
                "width": 800, "height": 540, "dark": False, "english": True,
            })
            assert xopen.get("ok"), xopen
            xsid, xeid = xopen["session"], xopen["editor"]
            xpng = tmp_dir / "xlsx.png"
            assert call({"op": "render", "editor": xeid, "width": 800, "height": 540, "outPath": str(xpng)}).get("ok")
            xedit = call({
                "op": "execute", "session": xsid, "editor": xeid, "expected": 0,
                "command": {"action": "set_formula", "sheet": 0, "row": 0, "col": 2, "formula": "=SUM(1,2,3)"},
            })
            assert xedit.get("ok") and xedit["revision"] == 1, xedit
            assert call({"op": "close", "session": xsid, "editor": xeid, "discard": True}).get("ok")

            # 3. PPTX open + render
            popen = call({"op": "open", "kind": "pptx", "filePath": str(fixtures["pptx"]), "width": 800, "height": 540})
            assert popen.get("ok"), popen
            ppng = tmp_dir / "pptx.png"
            assert call({"op": "render", "editor": popen["editor"], "width": 800, "height": 540, "outPath": str(ppng)}).get("ok")
            assert call({"op": "close", "session": popen["session"], "editor": popen["editor"], "discard": True}).get("ok")

        call({"op": "quit"})
    finally:
        proc.wait(timeout=5)
    assert proc.returncode == 0, f"koffice-bridge exited {proc.returncode}"
    # Verify koffice-cli --version also works from staged dir.
    cli_out = subprocess.check_output([str(stage_dir / "bin" / "koffice-cli"), "--version"], text=True).strip()
    assert cli_out, "empty koffice-cli --version"
    print(f"KOffice smoke OK: bridge PNG+edit+AI+export + koffice-cli {cli_out}")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--koffice-root", help="Path to external KOffice repository")
    parser.add_argument("--out", type=Path, default=STAGE_DIR, help="Staging output directory")
    parser.add_argument("--rebuild", action="store_true", help="Force rebuilding KOffice from source")
    parser.add_argument("--smoke", action="store_true", help="Run koffice-bridge end-to-end smoke check")
    args = parser.parse_args()
    koffice_root = resolve_koffice_root(args.koffice_root)
    staged = stage(koffice_root, args.out.resolve(), rebuild=args.rebuild)
    if args.smoke:
        smoke(koffice_root, staged)
    print(staged)


if __name__ == "__main__":
    main()
