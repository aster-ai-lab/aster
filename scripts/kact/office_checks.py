"""Independent checks of file format, relationships and persisted slide images."""
from pathlib import PurePosixPath
import posixpath
import struct
import xml.etree.ElementTree as ET
import zipfile
import zlib


def valid(test, tag):
    if not test:
        raise ValueError(tag)


def parts(path):
    with zipfile.ZipFile(path) as package:
        names = package.namelist()
        valid(len(names) == len(set(names)) and package.testzip() is None, "corrupt_package")
        valid({"[Content_Types].xml", "_rels/.rels"} <= set(names), "incomplete_opc")
        xml = {}
        for name in names:
            valid(not name.startswith("/") and ".." not in name.split("/"), "unsafe_part_name")
            if not name.endswith((".xml", ".rels")):
                continue
            xml[name] = root = ET.fromstring(package.read(name))
            if name.endswith(".rels"):
                parent = str(PurePosixPath(name).parent.parent)
                for link in root:
                    valid(link.get("TargetMode", "Internal") == "Internal", "external_relationship")
                    target = posixpath.normpath(posixpath.join(parent, link.attrib["Target"]))
                    valid(target.lstrip("/") in names, "dangling_relationship")
        return xml


def pixels(data, expected_width, expected_height):
    """Decode RGBA/RGB PNG scanlines without relying on the producer."""
    valid(data[:8] == b"\x89PNG\r\n\x1a\n", "missing_png_header")
    pos = 8
    payload = bytearray()
    types = []
    while pos + 12 <= len(data):
        size, code = struct.unpack_from(">I4s", data, pos)
        end = pos + size + 8
        valid(end + 4 <= len(data) and zlib.crc32(data[pos+4:end]) == struct.unpack_from(">I", data, end)[0],
              "png_checksum")
        chunk = data[pos+8:end]
        types.append(code)
        if code == b"IHDR":
            w, h, bits, color, method, filt, interlace = struct.unpack(">IIBBBBB", chunk)
            valid((w, h, bits, method, filt, interlace) == (expected_width, expected_height, 8, 0, 0, 0)
                  and color in (2, 6), "png_geometry")
            channels = 4 if color == 6 else 3
        elif code == b"IDAT":
            payload.extend(chunk)
        pos = end + 4
    valid(types and types[0] == b"IHDR" and types[-1] == b"IEND" and pos == len(data), "png_framing")
    width = w * channels
    expected = h * (width + 1)
    dec = zlib.decompressobj()
    raw = dec.decompress(payload, expected + 1)
    valid(len(raw) == expected and dec.eof and not dec.unused_data, "png_length")
    result = []
    prior = bytes(width)
    for start in range(0, expected, width + 1):
        kind = raw[start]
        valid(kind <= 4, "png_filter")
        line = bytearray(raw[start + 1:start + 1 + width])
        if kind:
            for j, delta in enumerate(line):
                a = line[j-channels] if j >= channels else 0
                b = prior[j]
                c = prior[j-channels] if j >= channels else 0
                p = a + b - c
                paeth = min((a, b, c), key=lambda v: abs(p - v))
                line[j] = (delta + (0, a, b, (a+b)//2, paeth)[kind]) & 255
        result.append([bytes(line[j:j+channels]) for j in range(0, width, channels)])
        prior = line
    return result


def inspect_artifact(path):
    kind = path.suffix[1:]
    if kind == "png":
        rows = pixels(path.read_bytes(), 96, 64)
        valid(all(px[:3] == b"\x11\x66\xcc" and px[3:] in (b"", b"\xff") for row in rows for px in row),
              "incorrect_png_color")
        return
    xml = parts(path)
    if kind == "docx":
        root = xml["word/document.xml"]
        lines = ["".join(t.text or "" for t in p.findall(".//{*}t")) for p in root.findall(".//{*}p")]
        valid([s for s in lines if s] == ["Morgan 37 & Ash 58", "Month", "Count", "July", "63"]
              and len(root.findall(".//{*}tr")) == 2, "incorrect_docx")
    elif kind == "xlsx":
        root = xml["xl/worksheets/sheet1.xml"]
        cells = {n.attrib["r"]: n for n in root.findall(".//{*}c")}
        valid([n.get("name") for n in xml["xl/workbook.xml"].findall(".//{*}sheet")] == ["Cost"]
              and [float(cells[q].findtext("{*}v")) for q in ("A1", "B1", "C1")] == [37, 58, 95]
              and cells["C1"].findtext("{*}f", "").replace(" ", "").upper() == "SUM(A1:B1)", "incorrect_xlsx")
    elif kind == "pptx":
        valid(len(xml["ppt/presentation.xml"].findall(".//{*}sldId")) == 2, "slide_count")
        for i, lines in enumerate([["Review", "July 63"], ["Next", "August 74"]], 1):
            chars = xml[f"ppt/slides/slide{i}.xml"].findall(".//{*}t")
            valid([t.text for t in chars if t.text] == lines, "incorrect_slide")
    elif kind:
        raise ValueError("unknown_artifact")
