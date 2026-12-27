"""Exercise a real interrupted tool turn via the shipped desktop RPC and renderer."""
import argparse
from contextlib import ExitStack
import json
from pathlib import Path
from urllib.parse import urlsplit, urlunsplit

from playwright.sync_api import sync_playwright

import bombadil
from candidate import dump
from interrupted_followup import Model
from live_cli import identity, verify_child
from quality_external import require
from toolchain import ROOT, sha


def run(app, pair, browser, restart=False):
    with bombadil.fixture(pair) as (server, env, work):
        server.RequestHandlerClass = Model
        server.phase = "task"
        (work / "note.txt").write_bytes(b"settled-result")
        methods = []
        errors = []

        def open_thread(stack, path=None):
            addr = stack.enter_context(bombadil.served(app, env, work, server))
            if path:
                addr = urlunsplit(urlsplit(addr)._replace(path=path, query="lang=en"))
            page = browser.new_page(viewport=dict(width=900, height=720))
            stack.callback(page.close)
            page.set_default_timeout(45000)
            page.on("pageerror", lambda _: errors.append("renderer"))
            page.on("websocket", lambda socket: socket.on("framesent", lambda frame:
                    methods.append(json.loads(frame).get("method"))))
            page.route("**/*", lambda route: route.continue_() if
                       urlsplit(route.request.url).netloc == urlsplit(addr).netloc else route.abort())
            page.goto(addr, wait_until="domcontentloaded")
            return (page, page.locator("textarea[data-composer]").first,
                    page.get_by_role("button", name="Continue interrupted task", exact=True))

        with ExitStack() as stack:
            try:
                page, composer, button = open_thread(stack)
                composer.fill("original-task")
                page.get_by_role("button", name="Send", exact=True).click()
                button.wait_for()
                require(verify_child(server.parent, server.agent), "wrong companion")
                require(server.phase == "interrupt", "missing tool result")
                if restart:
                    path = urlsplit(page.url).path
                    require(path.startswith("/t/"), "expected thread URL")
                    first = server.parent
                    stack.close()
                    page, composer, button = open_thread(stack, path)
                    require(server.parent != first, "old host still active")
                    composer.wait_for()
                    page.get_by_text("original-task", exact=True).last.wait_for()
                    check = page.get_by_role("button", name="Check recovery", exact=True)
                    button.or_(check).first.wait_for()
                    if check.is_visible():
                        check.click()
                    button.wait_for()
                    require(verify_child(server.parent, server.agent), "wrong restarted companion")
                composer.fill("unsent draft")
                server.phase = "followup"
                button.click()
                page.locator("[data-quote-source][data-find-text]").get_by_text("done", exact=True).last.wait_for()
                button.wait_for(state="hidden")
                require(composer.input_value() == "unsent draft", "lost draft")
                require(not errors and methods.count("threads.start") == 1
                        and methods.count("threads.interruptedTurn") >= 1 + int(restart)
                        and methods.count("threads.resumeInterruptedTurn") == 1
                        and "threads.send" not in methods, "unexpected dispatch")
                users = [m for m in server.messages if m["role"] == "user"]
                results = [m for m in server.messages if m["role"] == "tool"]
                require(len(users) == len(results) == 1 and "original-task" in str(users[0]["content"])
                        and "settled-result" in str(results[0]["content"]), "lost or duplicated history")
                return dict(app=app, restarted=restart, prompts=len(users), observations=len(results), resumes=1,
                            draft_preserved=True, host=sha(ROOT/"apps"/app/"target/debug/aster-client"))
            finally:
                print(app, "restart" if restart else "live", {m: methods.count(m) for m in ("threads.start", "threads.interruptedTurn",
                      "threads.resumeInterruptedTurn", "threads.send")}, server.phase, len(errors), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pair", required=True, type=Path)
    parser.add_argument("--out", required=True, type=Path)
    args = parser.parse_args()
    pair = args.pair.resolve(strict=True)
    before = identity(pair/"aster")
    with sync_playwright() as p:
        browser = p.chromium.launch()
        try:
            rows = [run(app, pair, browser, restart) for restart in (False, True) for app in ("desktop", "work")]
        finally:
            browser.close()
    require(before == identity(pair/"aster"), "pair changed")
    dump(args.out, dict(pair=before, results=rows, release_eligible=False))


if __name__ == "__main__":
    main()
