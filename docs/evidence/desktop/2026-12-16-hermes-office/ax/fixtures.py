import json
from pathlib import Path
from shutil import copyfile
from zipfile import ZipFile, ZIP_DEFLATED


def prepare(root):
    copyfile(root / "apps/studio/tests/e2e/document-tools/fixtures/formatted-layout.docx", "report.docx")
    copyfile(root / "tests/fixtures/office/evaluation-numeric-display.xlsx", "sheet.xlsx")
    with ZipFile("report.docx") as doc, ZipFile("updated.docx", "w", ZIP_DEFLATED) as out:
        for part in doc.namelist():
            out.writestr(part, doc.read(part).replace(b"Formatted report", b"Updated report"))
    with ZipFile("ledger.xlsx", "w", ZIP_DEFLATED) as book:
        sheets = ["明细", "汇总", "空表"]
        names = "".join(f'<sheet name="{name}" r:id="r{i}"/>' for i, name in enumerate(sheets))
        book.writestr("xl/workbook.xml", f"<workbook><sheets>{names}</sheets></workbook>")
        rels = "".join(f'<Relationship Id="r{i}" Target="worksheets/sheet{i}.xml"/>' for i in range(3))
        book.writestr("xl/_rels/workbook.xml.rels", f"<Relationships>{rels}</Relationships>")
        book.writestr("xl/sharedStrings.xml", "<sst><si><t>00123</t></si></sst>")
        for i, row in enumerate(['<row r="3"><c r="C3" t="s"><v>0</v></c></row>',
                                 '<row r="1"><c r="A1"><f>100+23</f><v>123</v></c></row>', ""]):
            book.writestr(f"xl/worksheets/sheet{i}.xml", f"<worksheet><sheetData>{row}</sheetData></worksheet>")
    with ZipFile("deck.pptx", "w", ZIP_DEFLATED) as deck:
        deck.writestr("ppt/presentation.xml", '<p:presentation><p:sldIdLst><p:sldId r:id="b"/><p:sldId r:id="a"/></p:sldIdLst></p:presentation>')
        deck.writestr("ppt/_rels/presentation.xml.rels", '<Relationships><Relationship Id="a" Type="office/slide" Target="slides/slide1.xml"/><Relationship Id="b" Type="office/slide" Target="slides/slide2.xml"/></Relationships>')
        for i, text in enumerate(["Second slide", "First slide"], 1):
            deck.writestr(f"ppt/slides/slide{i}.xml", f"<p:sld><p:cSld><p:spTree><p:sp><p:txBody><a:p><a:r><a:t>{text}</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld></p:sld>")
    Path("broken.docx").write_bytes(b"PK\x03\x04xx")
    with open("large.xlsx", "wb") as f:
        f.truncate(16 * 1024 * 1024 + 1)
    names = ["report.docx", "sheet.xlsx", "ledger.xlsx", "deck.pptx", "broken.docx", "large.xlsx"]
    Path("fixtures.json").write_text(json.dumps(dict.fromkeys(names)), encoding="utf-8")
