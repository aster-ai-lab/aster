"""Verify the built mock web client for #420.

Build each app with pnpm exec vite build --mode mock --outDir <dist>.
Supply a fresh Chromium or an isolated loopback CDP browser. For a remote
browser, reverse-forward the same HTTP port on loopback to this machine.
"""
import argparse
import functools
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Thread

from playwright.sync_api import expect, sync_playwright


class LocalServer(ThreadingHTTPServer):
    request_queue_size = 128


class Handler(SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path.startswith("/t/"):
            self.path = "/index.html"
        super().do_GET()


def check(browser, origin, name, width, lang, theme, screenshots):
    prefix = f"{name}-{width}-{lang}-{theme}"
    page = browser.new_page(viewport={"width": width, "height": 800},
                            locale="en-US", reduced_motion="reduce")
    page.set_default_timeout(30000)
    errors = []
    page.on("pageerror", lambda error: errors.append(type(error).__name__))
    page.on("requestfailed", lambda request: errors.append(request.failure or "request failed"))
    try:
        page.goto(f"{origin}/t/devin%3Atool-heavy-render?theme={theme}&lang={lang}", timeout=80000)
        groups = page.locator('[data-work-group="done"]')
        groups.first.wait_for()
        page.wait_for_function("""document.fonts.status === 'loaded' &&
            document.querySelectorAll('[data-work-group]').length >= 2""")
        group = groups.last
        previous = groups.nth(-2)
        labels = {
            "en": ["First step", "Last step", "Collapse steps"],
            "zh": ["回到记录顶部", "跳到记录底部", "收起记录"],
        }[lang]

        def header(element):
            return element.locator('[role="button"][aria-expanded]').first

        first, last, fold = (group.get_by_role("button", name=label, exact=True) for label in labels)
        scroller = group.locator("xpath=ancestor::*[contains(@class,'overflow-y-auto')]").last
        expect(header(group)).to_have_attribute("aria-expanded", "false")
        for control in first, last, fold:
            expect(control).to_have_count(0)
        print("PASS", prefix, "collapsed default, no controls")

        # Reading older steps starts with a user scroll, which releases auto-follow.
        bounds = scroller.bounding_box()
        top = header(group).bounding_box()["y"] - bounds["y"]
        if top < 0:
            page.mouse.move(bounds["x"] + bounds["width"] / 2, bounds["y"] + bounds["height"] / 2)
            page.mouse.wheel(0, round(top - bounds["height"] / 3))
            expect(header(group)).to_be_in_viewport(ratio=.99)
        header(group).click()
        expect(header(group)).to_have_attribute("aria-expanded", "true")
        entries = group.locator("[data-item-id]")
        expect(entries).to_have_count(63)
        expect(entries.first).to_be_in_viewport()
        rect = scroller.bounding_box()
        assert scroller.evaluate("""el => getComputedStyle(el).overflowY === 'auto' &&
            el.scrollWidth <= el.clientWidth + 1""")

        def middle():
            page.mouse.move(rect["x"] + rect["width"] * .52, rect["y"] + rect["height"] * .6)
            page.mouse.wheel(0, 800)
            expect(entries.first).not_to_be_in_viewport()
            expect(entries.last).not_to_be_in_viewport()
            for control in first, last, fold:
                expect(control).to_be_in_viewport(ratio=.99)
                assert control.evaluate("""el => {
                    const box = el.getBoundingClientRect();
                    return el.contains(document.elementFromPoint(
                        box.left + box.width / 2, box.top + box.height / 2));
                }"""), "Another control covers the group action"
                control.click(trial=True)
            offsets = group.evaluate("""el => {
                const viewport = el.closest('.overflow-y-auto').getBoundingClientRect();
                const row = el.getBoundingClientRect();
                const heading = el.querySelector('[aria-expanded]').getBoundingClientRect();
                return [heading.top - viewport.top, row.top - viewport.top, viewport.bottom - row.bottom];
            }""")
            assert 0 <= offsets[0] <= 6 and offsets[1] < -100 and offsets[2] < -100, offsets

        middle()
        print("PASS", prefix, "pinned controls, no overlap")
        if screenshots:
            page.screenshot(path=screenshots / f"{prefix}-middle.png")
        first.click()
        expect(entries.first).to_be_in_viewport(ratio=.98)
        expect(entries.last).not_to_be_in_viewport()
        expect(last).to_be_in_viewport(ratio=.99)
        assert abs(group.bounding_box()["y"] - rect["y"]) <= 1
        last.focus()
        page.keyboard.press("Enter")
        expect(entries.last).to_be_in_viewport(ratio=.98)
        expect(entries.first).not_to_be_in_viewport()
        box = group.bounding_box()
        assert abs(box["y"] + box["height"] - rect["y"] - rect["height"]) < 3
        print("PASS", prefix, "first by click and last by keyboard inside this group")

        expect(fold).to_be_in_viewport(ratio=.99)
        fold.click()
        expect(header(group)).to_have_attribute("aria-expanded", "false")
        expect(header(group)).to_be_focused()
        expect(header(group)).to_be_in_viewport(ratio=.99)
        expect(entries).to_have_count(0)
        print("PASS", prefix, "collapse from last, focus restored")

        header(previous).click()
        expect(header(previous)).to_have_attribute("aria-expanded", "true")
        expect(previous.locator("[data-item-id]")).to_have_count(58)
        header(group).click()
        expect(entries).to_have_count(63)
        expect(header(previous)).to_have_attribute("aria-expanded", "true")
        first.click()
        middle()
        fold.focus()
        page.keyboard.press("Space")
        expect(header(group)).to_have_attribute("aria-expanded", "false")
        expect(header(group)).to_be_in_viewport(ratio=.99)
        expect(header(previous)).to_have_attribute("aria-expanded", "true")
        assert not errors, errors
        print("PASS", prefix, "121 steps, one of two groups collapsed from middle by keyboard")
    except Exception:
        if screenshots:
            page.screenshot(path=screenshots / f"{prefix}-failure.png")
        raise
    finally:
        page.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("app", choices=["desktop", "work"])
    parser.add_argument("dist", type=Path)
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--cdp-port", type=int)
    parser.add_argument("--screenshots", type=Path)
    args = parser.parse_args()
    if not __debug__:
        parser.error("Assertions must be enabled")
    if not (args.dist / "index.html").is_file():
        parser.error("Expected a freshly built mock client")
    if args.screenshots:
        args.screenshots.mkdir(parents=True, exist_ok=True)
    handler = functools.partial(Handler, directory=str(args.dist.resolve()))
    with LocalServer(("127.0.0.1", args.port), handler) as server, sync_playwright() as playwright:
        origin = f"http://127.0.0.1:{server.server_port}"
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            browser = (playwright.chromium.connect_over_cdp(f"http://127.0.0.1:{args.cdp_port}")
                       if args.cdp_port else playwright.chromium.launch(headless=True))
            print("BROWSER", browser.version)
            try:
                check(browser, origin, args.app, 1360, "en", "light", args.screenshots)
                check(browser, origin, args.app, 380, "zh", "dark", args.screenshots)
            finally:
                browser.close()
        finally:
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    main()
