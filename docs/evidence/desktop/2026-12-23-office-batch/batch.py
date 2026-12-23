"""Exercise four real workspace editors against an isolated client and synthetic agent reply."""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path
from xml.etree import ElementTree
from urllib.parse import urlencode, urlsplit
from playwright.sync_api import sync_playwright

app = sys.argv[1]
assert app in ("desktop", "work")
fixtures = Path("/tmp/aster-batch") / app
selectors = {"md": "textarea", "xlsx": ".fortune-sheet-canvas",
             "pptx": "[data-slide-index='0']", "docx": ".ProseMirror[contenteditable=true] p"}


def exercise(page, project, origin, cwd, refresh=lambda: None):
    page.set_default_timeout(9000)
    errors = []
    page.on("pageerror", lambda error: errors.append(error.message[:120]))
    assert origin.hostname == "127.0.0.1"
    query = urlencode(dict(cwd=cwd, workspace="windows", name="sample.md", lang="en"))
    page.goto(origin._replace(path="/scripts/office/index.html", query=query,
              fragment=origin.fragment.removeprefix("token=")).geturl(), wait_until="domcontentloaded")
    pane = page.get_by_role("tabpanel")
    button = lambda text: pane.get_by_role("button", name=text, exact=True)
    tab = lambda ext: page.get_by_role("tab", name="sample."+ext, exact=True)
    for ext, selector in selectors.items():
        if ext != "md":
            page.evaluate("(name)=>window.openFile(name)", "sample."+ext)
        tab(ext).wait_for()
        button("Edit").click()
        pane.locator(selector).first.wait_for()
        page.locator("[data-office-batch]").wait_for()
    page.locator("[data-office-batch]").click()
    checkboxes = page.locator("[data-office-batch-doc]")
    assert checkboxes.count() == 4
    for ext in selectors:
        checkbox = page.locator(f'[data-office-batch-doc][value="sample.{ext}"]')
        assert checkbox.is_checked() == (ext == "docx")
        checkbox.check()
    page.locator("[data-office-batch-review]").click()
    preview = pane.locator("details pre").first
    pane.locator("details summary").first.click()
    preview.wait_for()
    prompt = preview.text_content()
    items = json.loads(prompt.split("\n```json")[0].split("\n", 3)[3])
    expected = {"docx": ["Aster sample", "Aster sample", "Third paragraph"],
                "md": [(fixtures/"sample.md").read_text(encoding="utf-8")],
                "xlsx": ["Title", "Value", "Test", "5"], "pptx": ["Office sample"]}
    changes = []
    assert len(items) == 9
    for ext, source in expected.items():
        targets = [item for item in items if item["label"].startswith("sample."+ext+" · ")]
        assert [item["before"] for item in targets] == source
        after = source[0].replace("Aster sample", "Updated-md") if ext == "md" else "Updated-"+ext
        changes.append(dict(targetId=targets[0]["targetId"], after=after, reason="Fixture"))
    page.evaluate("arr=>window.testChanges=arr", changes)
    button("Send").click()
    button("Apply all changes (4)").click()
    refresh()
    for ext in selectors:
        tab(ext).filter(has_text="●").wait_for()
        assert (fixtures/("sample."+ext)).read_bytes() == (project/("sample."+ext)).read_bytes()
    print(app, "four drafts changed only")
    for ext in selectors:
        tab(ext).click()
        button("Save").click()
        tab(ext).filter(has_not_text="●").wait_for()
        refresh()
        path = project/("sample."+ext)
        if ext == "md":
            assert path.read_bytes() == (fixtures/path.name).read_bytes().replace(b"Aster sample", b"Updated-md")
            button("Edit").click()
            pane.locator(selectors[ext]).first.wait_for()
        else:
            with zipfile.ZipFile(path) as z:
                assert z.testzip() is None
                part = {"xlsx": "xl/worksheets/sheet1.xml", "docx": "word/document.xml",
                        "pptx": "ppt/slides/slide1.xml"}[ext]
                root = ElementTree.fromstring(z.read(part))
                if ext == "xlsx":
                    shared = []
                    if "xl/sharedStrings.xml" in z.namelist():
                        table = ElementTree.fromstring(z.read("xl/sharedStrings.xml"))
                        shared = ["".join(item.itertext()) for item in table]
                    cells = {}
                    for cell in root.iterfind(".//{*}c"):
                        value = cell.findtext("{*}v") or cell.findtext("{*}is/{*}t")
                        if value is not None:
                            cells[cell.get("r")] = shared[int(value)] if cell.get("t") == "s" else value
                    assert cells == {"A1": "Updated-xlsx", "B1": "Value", "A2": "Test", "B2": "5"}, cells
                else:
                    values = [node.text for node in root.iterfind(".//{*}t") if node.text]
                    assert values == ["Updated-"+ext, *expected[ext][1:]], values
    print(app, "four files saved and checked")
    # Force a live editor revision change after review. Word is staged last.
    page.locator("[data-office-batch]").click()
    for ext in selectors:
        page.locator(f'[data-office-batch-doc][value="sample.{ext}"]').check()
    page.locator("[data-office-batch-review]").click()
    if not preview.is_visible():
        pane.locator("details summary").first.click()
    preview.wait_for()
    changes = [dict(change, after="Must not apply") for change in reversed(changes)]
    page.evaluate("arr=>window.testChanges=arr", changes)
    button("Send").click()
    apply = button("Apply all changes (4)")
    apply.wait_for()
    paragraph = pane.locator(selectors["docx"]).first
    pane.locator(".ProseMirror[contenteditable=true]").first.focus()
    page.keyboard.press("ControlOrMeta+ArrowUp")
    page.keyboard.press("End")
    page.keyboard.insert_text("Manual")
    apply.click()
    page.get_by_text("Selection changed. Select it again.", exact=True).first.wait_for()
    assert "Manual" in paragraph.text_content() and "Updated-docx" in paragraph.text_content()
    for ext in selectors:
        assert ("●" in tab(ext).text_content()) == (ext == "docx")
    print(app, "stale Word draft prevented all four edits")
    assert not errors, errors


if len(sys.argv) == 3:
    # A Windows host running the isolated workspace fixture with SSH and CDP forwarding.
    base = Path(sys.argv[2])
    fixtures = base / app
    origin = urlsplit((base / (app + ".url")).read_text().strip())
    remote = os.environ["OFFICE_WINDOWS_DIR"].rstrip("/") + "/" + app
    project = base / (app + "-batch")
    project.mkdir(exist_ok=True)

    def fetch():
        subprocess.run(["scp", "-q", "-o", "BatchMode=yes", "-o", "BindAddress=" + os.environ["OFFICE_BIND"],
                        os.environ["OFFICE_SSH"] + ":" + remote + "/sample.*", project], check=True)

    with sync_playwright() as pw:
        page = pw.chromium.connect_over_cdp("http://127.0.0.1:19386").contexts[0].pages[0]
        page.add_init_script('window.__ASTER_DESKTOP__={platform:"windows",chrome:"custom"}')
        exercise(page, project, origin, remote, fetch)
    sys.exit(0)

with tempfile.TemporaryDirectory() as temp, sync_playwright() as pw:
    home = Path(temp)
    project = home / "项目 文档"
    project.mkdir()
    for ext in selectors:
        shutil.copy(fixtures / ("sample."+ext), project)
    env = dict(ASTER_WEB_DIR=str(fixtures/"dist"), HOME=temp, ASTER_HOME=temp,
               TOWORK_HOME=temp, ASTER_STATE_HOME=temp, PATH="/usr/bin:/bin", TMPDIR=temp)
    server = subprocess.Popen([Path.cwd()/"apps"/app/"target/debug/aster-client", "serve", "--port", "0"],
                              env=env, cwd=project, stdout=subprocess.PIPE)
    try:
        browser = pw.chromium.launch(headless=True)
        page = browser.new_page(viewport={"width": 1480, "height": 920})
        try:
            exercise(page, project, urlsplit(server.stdout.readline().decode().strip()), str(project))
        except Exception:
            print(page.locator("body").inner_text()[-500:])
            raise
        finally:
            browser.close()
    finally:
        server.terminate()
        server.wait(timeout=5)
