"""Check original and reopened WebView2 fixture directories in pairs."""

import sys
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path

EXPECTED = {
    "pptx": ("ppt/slides/slide1.xml", ["Reviewed"]),
    "docx": ("word/document.xml", ["Aster sample", "Reviewed", "Third paragraph"]),
    "xlsx": ("xl/worksheets/sheet1.xml", ["Reviewed", "Value", "Test", "5"]),
}
SETTINGS = (
    b'<calcPr calcMode="auto" fullCalcOnLoad="0" forceFullCalc="0" iterate="0" '
    b'iterateCount="100" iterateDelta="0.001" fullPrecision="1"/>'
)


def verify(original, saved):
    for ext, (part, expected) in EXPECTED.items():
        name = f"sample.{ext}"
        with zipfile.ZipFile(original / name) as source, zipfile.ZipFile(saved / name) as result:
            assert result.testzip() is None
            assert list(ET.fromstring(result.read(part)).itertext()) == expected
            members = set(source.namelist())
            assert set(result.namelist()) == members | ({"xl/"} if ext == "xlsx" else set())
            changed = {key for key in members if result.read(key) != source.read(key)}
            if ext == "xlsx":
                book = "xl/workbook.xml"
                assert result.read(book).replace(SETTINGS, b"") == source.read(book).replace(b"\r\n", b"")
                assert changed == {part, book}
            else:
                assert changed == {part}
        print("PASS", saved.name, name)
    before = (original / "sample.md").read_bytes()
    assert (saved / "sample.md").read_bytes() == before.replace(b"Aster sample", b"Reviewed")
    print("PASS", saved.name, "sample.md")


if __name__ == "__main__":
    verify(Path(sys.argv[1]), Path(sys.argv[2]))
