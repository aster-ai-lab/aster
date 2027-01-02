#!/usr/bin/env python3
"""Pixel, contrast, frame-diff, and HTML visual gallery auditor for Aster TUI PNGs."""

from __future__ import annotations

import html
import json
import math
import struct
import zlib
from pathlib import Path
from typing import Any


def _decode_png_rgb(path: Path) -> tuple[int, int, bytes]:
    """Decode PNG into (width, height, rgb_bytes) using Pillow if present, else pure-Python."""
    try:
        from PIL import Image  # type: ignore

        with Image.open(path) as img:
            rgb = img.convert("RGB")
            return rgb.width, rgb.height, rgb.tobytes()
    except ImportError:
        pass

    data = path.read_bytes()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError(f"Not a valid PNG: {path}")
    pos = 8
    width = height = bit_depth = color_type = 0
    idat = bytearray()
    while pos < len(data):
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        ctype = data[pos + 4 : pos + 8]
        chunk = data[pos + 8 : pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            width, height, bit_depth, color_type = struct.unpack(">IIBB", chunk[:10])
        elif ctype == b"IDAT":
            idat.extend(chunk)
        elif ctype == b"IEND":
            break
    if bit_depth != 8 or color_type not in (2, 6):
        raise ValueError(f"Unsupported PNG format bit_depth={bit_depth} color_type={color_type}")
    bpp = 3 if color_type == 2 else 4
    stride = width * bpp
    raw = zlib.decompress(bytes(idat))
    out = bytearray(width * height * 3)
    prev = bytearray(stride)
    src = 0
    dst = 0
    for _ in range(height):
        ftype = raw[src]
        src += 1
        row = bytearray(raw[src : src + stride])
        src += stride
        if ftype == 1:  # Sub
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif ftype == 2:  # Up
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif ftype == 3:  # Average
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((a + prev[i]) >> 1)) & 0xFF
        elif ftype == 4:  # Paeth
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                row[i] = (row[i] + pr) & 0xFF
        prev = row
        if bpp == 3:
            out[dst : dst + stride] = row
            dst += stride
        else:
            for x in range(0, stride, 4):
                out[dst] = row[x]
                out[dst + 1] = row[x + 1]
                out[dst + 2] = row[x + 2]
                dst += 3
    return width, height, bytes(out)


def analyze_png(path: Path) -> dict[str, Any]:
    """Compute visual quality metrics on the interior terminal content area (skipping macOS title bar)."""
    w, h, rgb = _decode_png_rgb(path)
    y0 = min(int(h * 0.10), 70)
    y1 = max(y0 + 1, int(h * 0.96))
    x0 = int(w * 0.02)
    x1 = max(x0 + 1, int(w * 0.98))

    # Subsample stride 4 for speed
    lumas = []
    for y in range(y0, y1, 4):
        row_off = y * w * 3
        for x in range(x0, x1, 4):
            i = row_off + x * 3
            r, g, b = rgb[i], rgb[i + 1], rgb[i + 2]
            lumas.append(0.2126 * r + 0.7152 * g + 0.0722 * b)

    n = max(1, len(lumas))
    mean = sum(lumas) / n
    var = sum((v - mean) ** 2 for v in lumas) / n
    std = math.sqrt(var)
    # Estimate background as median luminance and foreground ratio as pixels differing by >=20 luma
    sl = sorted(lumas)
    bg = sl[n // 2]
    fg_ratio = sum(1 for v in lumas if abs(v - bg) >= 20.0) / n

    return {
        "width": w,
        "height": h,
        "mean_luma": round(mean, 2),
        "bg_luma": round(bg, 2),
        "std_luma": round(std, 2),
        "fg_ratio": round(fg_ratio, 4),
        "non_blank": std >= 3.0 and fg_ratio >= 0.005,
    }


def frame_diff_ratio(path_a: Path, path_b: Path) -> float:
    """Return fraction of sampled pixels that changed between two same-sized PNGs."""
    wa, ha, ra = _decode_png_rgb(path_a)
    wb, hb, rb = _decode_png_rgb(path_b)
    if (wa, ha) != (wb, hb):
        return 1.0
    changed = 0
    total = 0
    y0 = min(int(ha * 0.10), 70)
    for y in range(y0, ha, 4):
        row_off = y * wa * 3
        for x in range(0, wa, 4):
            i = row_off + x * 3
            if abs(ra[i] - rb[i]) + abs(ra[i + 1] - rb[i + 1]) + abs(ra[i + 2] - rb[i + 2]) >= 24:
                changed += 1
            total += 1
    return round(changed / max(1, total), 4)


def write_html_gallery(out_dir: Path, records: list[dict[str, Any]], title: str) -> Path:
    """Generate a self-contained visual verification HTML gallery."""
    cards = []
    for rec in records:
        rel = Path(rec["png"]).name
        m = rec.get("metrics", {})
        status = "PASS" if rec.get("ok") else "FAIL"
        color = "#16a34a" if rec.get("ok") else "#dc2626"
        cards.append(
            f'<div class="card">'
            f'<div class="hdr"><b>{html.escape(rec["name"])}</b> '
            f'<span style="color:{color};font-weight:700">{status}</span> '
            f'<span class="meta">{rec.get("rows")}×{rec.get("cols")} | '
            f'bg={m.get("bg_luma")} std={m.get("std_luma")} fg={m.get("fg_ratio")} | '
            f'stole_focus={rec.get("stole_focus")}</span></div>'
            f'<a href="{html.escape(rel)}" target="_blank"><img src="{html.escape(rel)}" loading="lazy"/></a>'
            f'</div>'
        )
    doc = f"""<!doctype html>
<html><head><meta charset="utf-8"><title>{html.escape(title)}</title>
<style>
body{{font-family:-apple-system,system-ui,sans-serif;background:#0f172a;color:#e2e8f0;margin:20px}}
h1{{font-size:20px}}
.grid{{display:grid;grid-template-columns:repeat(auto-fill,minmax(520px,1fr));gap:16px}}
.card{{background:#1e293b;border-radius:10px;padding:12px;border:1px solid #334155}}
.hdr{{display:flex;justify-content:space-between;align-items:center;margin-bottom:8px;font-size:13px}}
.meta{{color:#94a3b8;font-size:11px}}
img{{width:100%;border-radius:6px;border:1px solid #475569}}
</style></head><body>
<h1>{html.escape(title)} ({sum(1 for r in records if r.get("ok"))}/{len(records)} PASS)</h1>
<div class="grid">{''.join(cards)}</div>
</body></html>"""
    html_path = out_dir / "gallery.html"
    html_path.write_text(doc, encoding="utf-8")
    (out_dir / "visual_report.json").write_text(json.dumps(records, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    return html_path
