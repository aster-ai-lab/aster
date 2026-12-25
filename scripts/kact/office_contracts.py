"""Cross-reader tests for the pure K document package.

Build verification/office/main.k and provide its path in ASTER_K_OFFICE_PROBE.
No code in this module is linked into the agent.
"""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
import warnings
import zipfile

from office_checks import parts, pixels

CHART = ('<svg xmlns="http://www.w3.org/2000/svg" width="320" height="180">'
         '<rect width="320" height="180" fill="#f7faff"/>'
         '<path d="M10 160 L100 80 L200 110 L300 20" fill="none" stroke="blue" stroke-width="4"/>'
         '<circle cx="100" cy="80" r="6" fill="#c81529"/></svg>')
DOC = dict(kind="docx", blocks=[dict(type="paragraph", text="Hello <world> & 全集 🍏"),
                                dict(type="table", rows=[["A", "B"], ["1", "2"]])])
BOOK = dict(kind="xlsx", sheets=[
    dict(name="明细", rows=[[225, 240, "=SUM(A1:B1)", {"formula": "SUM(A1:B1)", "number_format": "0.00"}],
                           [{"value": 0.1, "number_format": "0%"}, {"value": 45292, "number_format": "yyyy-mm-dd"}]]),
    dict(name="汇总", rows=[[{"formula": "'明细'!D1*2"}], [{"formula": "SEQUENCE(2)"}]])])
DECK = dict(kind="pptx", slides=[
    dict(title="毛利季度回顾", body=["利润提升", "时间缩短", "成本下降"]),
    dict(title="每周趋势", body=[], chart=dict(alt_text='趋势 & "指标" 图', svg=CHART))])


class TestOffice(unittest.TestCase):
    def setUp(self):
        self.binary = Path(os.environ["ASTER_K_OFFICE_PROBE"]).resolve(strict=True)
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name)
        self.src = self.work / "input.json"

    def produce(self, value, code=0):
        self.src.write_text(json.dumps(value, ensure_ascii=False), encoding="utf-8")
        output = self.work / ("sample." + value["kind"])
        cmd = subprocess.run([self.binary, self.src, output], capture_output=True, timeout=20)
        self.assertEqual(cmd.returncode, code, cmd.stderr[:1000])
        if code:
            self.assertFalse(output.exists())
        else:
            self.assertTrue(output.is_file())
        return output

    def read(self, path, node="", code=0):
        cmd = subprocess.run([self.binary, path, "-", path.suffix[1:], node], timeout=20, capture_output=True)
        self.assertEqual(cmd.returncode, code, cmd.stderr[:1000])
        if not code:
            return json.loads(cmd.stdout)

    def repack(self, path, modify=lambda k, v: v, extra=None):
        other = self.work / ("compressed" + path.suffix)
        with zipfile.ZipFile(path) as src, zipfile.ZipFile(other, "w", compression=zipfile.ZIP_DEFLATED) as dst:
            for name in src.namelist():
                dst.writestr(name, modify(name, src.read(name)))
            if extra:
                with warnings.catch_warnings():
                    warnings.simplefilter("ignore", UserWarning)
                    dst.writestr(extra, "unreferenced")
        return other

    def test_word(self):
        path = self.produce(DOC)
        parts(path)
        for item in (path, self.repack(path)):
            doc = self.read(item)
            self.assertEqual(doc["entries"][0]["text"], DOC["blocks"][0]["text"])
            self.assertEqual(self.read(item, "/body/tbl[1]/tr[2]/tc[2]")["node"]["text"], "2")
            self.read(item, "/body/p[4]", 5)

    def test_workbook(self):
        path = self.produce(BOOK)
        xml = parts(path)
        cell = xml["xl/worksheets/sheet1.xml"].find('.//{*}c[@r="D1"]')
        self.assertEqual((cell.findtext("{*}f"), cell.findtext("{*}v")), ("SUM(A1:B1)", "465"))
        for item in path, self.repack(path):
            cells = {cell["path"]: cell for cell in self.read(item)["entries"]}
            self.assertEqual(cells["/明细/D1"]["value"], 465)
            self.assertEqual(cells["/明细/C1"]["value"], "=SUM(A1:B1)")
            self.assertEqual(cells["/明细/A2"]["format"]["numberFormat"], "0%")
            self.assertEqual(cells["/汇总/A1"]["value"], 930)
            self.assertEqual(self.read(item, "/汇总/A3")["node"]["value"], 2)

    def test_presentation(self):
        path = self.produce(DECK)
        xml = parts(path)
        page = xml["ppt/slides/slide2.xml"]
        self.assertEqual(page.find(".//{*}ph").get("type"), "title")
        self.assertEqual(page.find(".//{*}pic//{*}cNvPr").get("descr"), DECK["slides"][1]["chart"]["alt_text"])
        for i in [1, 2]:
            bottom = 0
            for box in xml[f"ppt/slides/slide{i}.xml"].findall(".//{*}xfrm"):
                origin, extent = box.find("{*}off"), box.find("{*}ext")
                self.assertGreaterEqual(int(origin.get("y")), bottom)
                bottom = int(origin.get("y")) + int(extent.get("cy"))
                self.assertLessEqual(bottom, 6858000)
                self.assertLessEqual(int(origin.get("x")) + int(extent.get("cx")), 12192000)
        with zipfile.ZipFile(path) as deck:
            rows = pixels(deck.read("ppt/media/chart2.png"), 320, 180)
        self.assertEqual(rows[0][0], bytes.fromhex("f7faffff"))
        self.assertEqual(rows[80][100], bytes.fromhex("c81529ff"))
        self.assertEqual(rows[20][300], bytes.fromhex("0000ffff"))
        self.assertEqual(self.read(path, "/slide[2]/picture[1]")["node"]["format"]["alt"],
                         DECK["slides"][1]["chart"]["alt_text"])

        def reverse(name, data):
            if name == "ppt/presentation.xml":
                return data.replace(b"rId2", b"temp").replace(b"rId3", b"rId2").replace(b"temp", b"rId3")
            return data

        self.assertEqual(self.read(self.repack(path, reverse), "/slide[1]/shape[1]")["node"]["text"], "每周趋势")

    def test_corrupt_package(self):
        doc = self.produce(DOC)
        for extra in ("word/document.xml", "../outside"):
            self.read(self.repack(doc, extra=extra), code=5)
        for invalid in (b"<root>missing end", b"<!DOCTYPE nested><root/>", b"<a></b>"):
            self.read(self.repack(doc, lambda k, v: invalid if k == "word/document.xml" else v), code=5)
        data = doc.read_bytes()
        for at in (0, 14, data.index(b"Hello"), len(data) - 4):
            corrupt = bytearray(data)
            corrupt[at] ^= 1
            doc.write_bytes(corrupt)
            self.read(doc, code=5)

    def test_bad_inputs_never_publish(self):
        tests = [dict(kind="docx", blocks=blocks) for blocks in (
            [], [dict(type="table", rows=[["a"], ["b", "c"]])], [dict(type="paragraph", text="a", extra=1)])]
        tests += [dict(kind="xlsx", sheets=[dict(name="A", rows=[[cell]])]) for cell in (
            dict(formula="1/0"), dict(formula="UNKNOWN_FUNCTION()"), dict(formula="SEQUENCE(10001)"),
            dict(formula="1+1", value=2), dict(formula="A1"), dict(value={}, number_format="0"))]
        tests += [dict(kind="pptx", slides=[dict(title="chart", body=body, chart=dict(svg=CHART, alt_text=alt))])
                  for body, alt in [(["overlap"], "chart"), ([], "")]]
        tests += [dict(kind="png", svg=svg) for svg in (
            '<svg width="10" height="10"><image href="file:///unavailable"/></svg>',
            '<svg width="10" height="10"><script/></svg>',
            '<svg width="4096" height="4096"/>',
            '<svg width="10" height="10"><rect fill="url(#external)"/></svg>',
            '<svg width="10" height="10"><g transform="scale(3)"/></svg>')]
        for item in tests:
            with self.subTest(item=item):
                self.produce(item, code=3)


if __name__ == "__main__":
    unittest.main()
