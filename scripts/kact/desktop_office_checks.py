"""File delivery and review against the actual paired editor, using synthetic Office files."""
import hashlib
import importlib.util
import io
import os
from pathlib import Path
from urllib.parse import urlsplit
import xml.etree.ElementTree as ET
import zipfile

from bombadil import fixture, served
from live_cli import verify_child
from quality_external import require
from toolchain import ROOT

OFFICE = ROOT / "docs/evidence/desktop/2026-12-23-e2e-office/office_e2e.py"
WORKFLOWS = ("links", "cards")
ORIGINAL = "销售报告一百件"
MANUAL = ORIGINAL + "Manual"
EXTERNAL = "第三方原稿"


def office_fixture(app, mode):
    # Keep the prior delivery contract, ledger assertions and independent OOXML checks.
    spec = importlib.util.spec_from_file_location("office_fixture", OFFICE)
    mod = importlib.util.module_from_spec(spec)
    params = {"OFFICE_TEST_APP": app, "OFFICE_CHAT_LINKS": "1" if mode == "links" else "0",
              "OFFICE_BATCH": "1", "OFFICE_DOCUMENT": "0"}
    previous = {key: os.environ.get(key) for key in params}
    try:
        os.environ.update(params)
        spec.loader.exec_module(mod)
    finally:
        for key, value in previous.items():
            if value is None:
                del os.environ[key]
            else:
                os.environ[key] = value
    return mod


def word(data):
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        require(archive.testzip() is None and len(archive.namelist()) == len(set(archive.namelist())), "bad copy")
        return "".join(ET.fromstring(archive.read("word/document.xml")).itertext())


def replace_word(file):
    buffer = io.BytesIO()
    with zipfile.ZipFile(file) as original, zipfile.ZipFile(buffer, "w") as other:
        for name in original.namelist():
            payload = original.read(name)
            if name == "word/document.xml":
                require(payload.count(ORIGINAL.encode()) == 1, "original paragraph ambiguous")
                payload = payload.replace(ORIGINAL.encode(), EXTERNAL.encode())
            other.writestr(name, payload)
    file.write_bytes(buffer.getvalue())
    require(EXTERNAL in word(file.read_bytes()), "third-party write failed")
    return buffer.getvalue()


def click_review(page, pane, doc, deck, server):
    page.locator("[data-office-batch]").click()
    boxes = page.locator("[data-office-batch-doc]")
    require(boxes.count() == 2 and boxes.evaluate_all("xs=>xs.filter(x=>x.checked).map(x=>x.value)") == [doc],
            "wrong default documents")
    page.locator(f'[data-office-batch-doc][value="{deck}"]').check()
    page.locator("[data-office-batch-review]").click()
    pane.locator('textarea[aria-label="Improve with AI"]').wait_for()
    require(len(server.frames) == 7, "early batch send")
    pane.get_by_role("button", name="Send", exact=True).click()
    apply = pane.get_by_role("button", name="Apply all changes (2)", exact=True)
    apply.wait_for()
    return apply


def exercise(page, addr, project, server, fixture_module):
    fx = fixture_module
    doc, deck, book = fx.DOC, fx.DECK, fx.BOOK
    composer = page.locator("textarea[data-composer]").first
    page.goto(addr, wait_until="domcontentloaded")
    page.get_by_text("qwen4 · " + fx.MODEL, exact=True).first.wait_for()
    composer.fill("请使用内置工具生成销售汇总表、文档与演示，再读回检查。")
    page.get_by_role("button", name="Send", exact=True).click()
    answer = page.locator("[data-quote-source][data-find-text]").filter(has_text=fx.DONE).first
    answer.wait_for(timeout=60000)
    require(verify_child(server.parent, server.agent), "wrong companion")
    fx.verify_files(project, server.frames)
    files = {name: (project / name).read_bytes() for name in fx.FILES}
    pane = page.locator('[data-workspace-pane="editor"]:visible').first
    tab = lambda name: page.get_by_role("tab", name=name, exact=True)
    button = lambda name: pane.get_by_role("button", name=name, exact=True)
    tab(book).wait_for()
    pane.locator(".fortune-sheet-canvas").first.wait_for()
    cards = page.locator("[data-office-delivery]")
    cards.nth(2).wait_for()
    require(cards.evaluate_all("ns=>ns.map(n=>n.dataset.officeDelivery)") == list(fx.FILES), "delivery order")
    if fx.CHAT:
        answer.locator("code").filter(has_text="foo.bar").wait_for()
        require(answer.locator("button.chat-file-ref").count() == 3, "incorrect links")
    button("Close").click()
    pane.get_by_text("合计", exact=True).wait_for()
    require(pane.locator("tbody td").all_text_contents() == ["合计", "37", "58", "5", "100"], "changed cells")
    for name in (deck, doc):
        if fx.CHAT:
            answer.locator(f'button.chat-file-ref[title="{name}"]').click()
        else:
            page.locator(f'[data-office-delivery="{name}"]').get_by_role("button", name="Open " + name).click()
        tab(name).wait_for()
        pos, anchor = pane.evaluate("(n,c)=>[n.getBoundingClientRect(),c.getBoundingClientRect()].map(r=>r.toJSON())",
                                    composer.element_handle())
        require(pos["width"] > 0 and pos["x"] > anchor["right"], "not in right workspace")
        if name == deck:
            pane.locator("[data-slide-index='0']").first.wait_for()
            if not fx.CHAT:
                button("Close").click()
                pane.get_by_text("销售概览", exact=True).wait_for()
                button("Next").click()
                pane.get_by_text("核对库存", exact=True).wait_for()
    paragraph = pane.locator('.ProseMirror[contenteditable="true"] p')
    target = paragraph.filter(has_text=ORIGINAL).first
    target.wait_for()
    apply = click_review(page, pane, doc, deck, server) if fx.CHAT else None
    target.click()
    page.keyboard.press("End")
    page.keyboard.insert_text("Manual")
    draft = paragraph.filter(has_text=MANUAL).first
    draft.wait_for()
    dirty = lambda name: "●" in tab(name).text_content()
    if apply:
        apply.click()
        page.get_by_text("Selection changed. Select it again.", exact=True).first.wait_for()
        require(dirty(doc) and not dirty(deck) and "已售出一百件" not in draft.text_content(), "partial batch applied")
        require(all((project / n).read_bytes() == data for n, data in files.items()), "early disk writes")
        return dict(deliveries=3, receipts=6, batch_rejected=True, draft_kept=True, untouched=3)

    disk = replace_word(project / doc)
    button("Save").click()
    conflict = pane.get_by_text("File changed on disk.", exact=True).first
    conflict.wait_for()
    draft.wait_for()
    button("Compare").click()
    compare = pane.get_by_role("region", name="Disk version")
    compare.get_by_text(EXTERNAL, exact=True).first.wait_for()
    require(draft.is_visible() and button("Compare").get_attribute("aria-pressed") == "true", "compare lost draft")
    button("Compare").click()
    compare.wait_for(state="hidden")
    with page.expect_download() as info:
        button("Save a copy").click()
    download = info.value
    require(download.suggested_filename == "copy-" + doc, "wrong copy name")
    copy = download.path().read_bytes()
    require(MANUAL in word(copy) and EXTERNAL not in word(copy) and "铅笔" in word(copy), "incorrect saved copy")
    require(dirty(doc) and (project / doc).read_bytes() == disk, "copy overwrote original")
    button("Reload").click()
    dialog = page.get_by_text("Discard draft and reload?", exact=True)
    dialog.wait_for()
    page.keyboard.press("Escape")
    dialog.wait_for(state="hidden")
    require(draft.is_visible() and dirty(doc), "cancel lost draft")
    button("Reload").click()
    dialog.wait_for()
    page.get_by_role("dialog").get_by_role("button", name="Discard draft and reload?", exact=True).click()
    conflict.wait_for(state="hidden")
    paragraph.filter(has_text=EXTERNAL).first.wait_for()
    require(not dirty(doc) and not draft.count() and (project / doc).read_bytes() == disk, "wrong reload")
    require(all((project / n).read_bytes() == files[n] for n in (book, deck)), "unrelated files changed")
    return dict(deliveries=3, receipts=6, compared=True, saved_copy=True, cancelled=True, reloaded=True,
                external_sha256=hashlib.sha256(disk).hexdigest(), copy_sha256=hashlib.sha256(copy).hexdigest())


def office(browser, pair, app, workflow):
    fx = office_fixture(app, workflow)
    with fixture(pair) as (server, env, work):
        env["ASTER_DEFAULT_MODEL"] = "qwen4/" + fx.MODEL
        Path(env["ASTER_CONFIG"]).write_text(
            f'default_model = "qwen4/{fx.MODEL}"\nimport_accounts = []\nproject_doc_max_bytes = 0\n'
            f'providers "qwen4" {{ protocol = "openai" base_url = "http://127.0.0.1:{server.server_port}/v1" '
            f'api_key = "synthetic" models "{fx.MODEL}" {{}} }}\n', encoding="utf-8")
        server.RequestHandlerClass = fx.Gateway
        server.frames = []
        with served(app, env, work, server) as addr:
            page = browser.new_page(locale="en-US", service_workers="block", viewport={"width":1480, "height":950})
            page.set_default_timeout(12000)
            page.route("**/*", lambda route: route.continue_() if
                       urlsplit(route.request.url).netloc == urlsplit(addr).netloc else route.abort())
            errors = []
            page.on("pageerror", lambda _: errors.append("page"))
            try:
                result = exercise(page, addr, work, server, fx)
                require(not errors and len(server.frames) == (8 if fx.CHAT else 7), "unexpected frames or editor error")
                return result
            finally:
                page.close()
