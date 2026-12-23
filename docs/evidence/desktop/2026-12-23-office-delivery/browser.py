"""Exercise generated-file cards with the shared Office tools fixture and isolated workspaces."""

import os
import sys
import tempfile
import threading
import time
import traceback
from http.server import ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlencode, urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "2026-12-23-e2e-office"))
import office_e2e as office


def exercise(page, endpoint, project, frames):
    page.route("**/*", lambda route: route.continue_()
               if urlsplit(route.request.url).netloc == endpoint.netloc else route.abort())
    query = urlencode({"agent": "aster", "project": str(project), "lang": "en"})
    page.goto(endpoint._replace(path="/new", query=query).geturl(), wait_until="domcontentloaded")
    page.get_by_text("qwen4 · " + office.MODEL, exact=True).first.wait_for()
    page.locator("textarea[data-composer]").first.fill("Generate and verify all three Office files.")
    page.get_by_role("button", name="Send", exact=True).click()
    answer = page.locator("[data-quote-source][data-find-text]").filter(has_text=office.DONE).first
    approvals = 0
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline and not answer.is_visible():
        allow = page.get_by_role("button", name="Yes, proceed", exact=True).first
        if allow.is_visible():
            if manual and approvals == 1:
                page.get_by_role("button", name="Open task workspace", exact=True).click()
                page.get_by_role("tab", name="Files", exact=True).wait_for()
                page.get_by_role("button", name="Collapse workspace", exact=True).click()
            allow.click()
            approvals += 1
        page.wait_for_timeout(200)
    assert answer.is_visible() and approvals == 3
    office.verify_files(project, frames)
    cards = page.locator("[data-office-delivery]")
    cards.nth(2).wait_for()
    assert cards.evaluate_all("(nodes) => nodes.map(n => n.dataset.officeDelivery)") == list(office.FILES)
    assert "Worksheets (1)" in cards.first.inner_text()
    assert "Slides (2)" in cards.last.inner_text()
    pane = page.locator('[data-workspace-pane="editor"]:visible').first
    if manual:
        assert not pane.count()
        print(office.APP, "PASS manual drawer choice", flush=True)
        return

    page.get_by_role("tab", name=office.BOOK, exact=True).wait_for()
    pane.wait_for()
    with page.expect_download() as download:
        cards.nth(1).get_by_role("button", name="Download " + office.DOC).click()
    assert download.value.suggested_filename == office.DOC
    assert download.value.path().read_bytes() == (project / office.DOC).read_bytes()
    cards.last.get_by_role("button", name="Open " + office.DECK).click()
    page.get_by_role("tab", name=office.DECK, exact=True).wait_for()
    pane.get_by_text("销售概览", exact=True).first.wait_for()
    page.reload()
    cards.nth(2).wait_for()
    assert cards.count() == 3 and not pane.count()
    print(office.APP, "PASS card order, metadata, auto-open, download, manual open and reload", flush=True)


if __name__ == "__main__":
    assert not office.WEBVIEW and os.environ.get("OFFICE_CHAT_LINKS") == "1"
    office.exercise = exercise
    for manual in (False, True):
        with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(("127.0.0.1", 0), office.Gateway) as gateway:
            gateway.frames = []
            threading.Thread(target=gateway.serve_forever, daemon=True).start()
            try:
                office.run(Path(tmp).resolve(), gateway)
            except Exception as error:
                line = next(f.lineno for f in reversed(traceback.extract_tb(error.__traceback__)) if f.filename == __file__)
                raise SystemExit(f"Delivery E2E failed ({type(error).__name__} at line {line})") from None
            finally:
                gateway.shutdown()
