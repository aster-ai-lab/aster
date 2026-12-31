"""Grant a real directory through the renderer and check the ACP tool boundary."""
import json
import os
from pathlib import Path
import subprocess
import time

from playwright.sync_api import expect, sync_playwright
from test_desktop_issue_replay import DesktopReplay
from tool_contracts import Playback, Spec
from toolchain import ROOT

case = DesktopReplay()
try:
    case.setUp()
    extra = case.root / "额外 目录"
    extra.mkdir()
    target = extra / "example.txt"
    target.write_text("granted-content", encoding="utf-8")
    assert "result" in case.rpc(case.stream, 10, "projects.add", {"path": str(case.workspace)})
    tid = case.send(2, "first")
    case.stream.close()
    case.stop_host(case.host)
    web_root = os.environ.get("ASTER_WEB_ROOT")
    case.env["ASTER_WEB_ROOT"] = str(Path(web_root).resolve(strict=True) if web_root else ROOT / "apps/desktop/apps/web/dist")
    case.connect()
    case.model.RequestHandlerClass = Playback
    executable = subprocess.check_output(["ps", "-p", str(case.host.pid), "-o", "comm="], text=True).strip()
    assert Path(os.environ["ASTER_K_DESKTOP_HOST"]).samefile(executable)
    port = case.stream.getpeername()[1]
    with sync_playwright() as pw:
        browser = pw.chromium.launch(channel="chrome", headless=True)
        page = browser.new_page()
        completed = []

        def observe(raw):
            event = json.loads(raw)
            if event.get("event") == "thread.completed" and event["data"]["thread"]["id"] == tid:
                completed.append(tid)

        page.on("websocket", lambda ws: ws.on("framereceived", observe))
        page.goto(f"http://127.0.0.1:{port}/t/{tid}?lang=en#token=codex-probe-token")
        composer = page.locator("textarea[data-composer]").first
        revoke = page.get_by_role("button", name="Revoke for next turn", exact=True)

        def grant():
            page.get_by_role("main").get_by_role("button", name="More actions", exact=True).click()
            page.get_by_role("menuitem", name="Allow folder read and write in this chat").click()
            folder = page.locator('input[name="path"]')
            folder.fill(str(extra))
            folder.press("Enter")
            page.get_by_role("button", name="Select folder", exact=True).click()
            expect(revoke).to_be_visible()

        def send(label, expected):
            case.model.active = Spec(label, "read", {"file_path": str(target)})
            case.model.sent, case.model.outputs, case.model.debug = 0, [], False
            previous = len(completed)
            composer.fill(label)
            composer.press("Enter")
            deadline = time.monotonic() + 20
            while len(completed) == previous and time.monotonic() < deadline:
                page.wait_for_timeout(100)
            if not case.model.outputs:
                print(label, case.model.sent, page.locator("body").inner_text()[-900:])
                print("composer", composer.input_value())
            assert len(completed) == previous + 1, (label, completed)
            assert case.model.outputs and expected in case.model.outputs[-1], (label, case.model.outputs[-1:])
            expect(page.get_by_text("RECORDED", exact=True).last).to_be_visible(timeout=10000)
            expect(page.get_by_role("button", name="Stop", exact=True)).to_have_count(0)

        grant()
        send("cold", "granted-content")
        send("warm", "granted-content")
        revoke.click()
        send("revoked", "workspace_boundary_escape")
        grant()
        page.reload()
        expect(composer).to_be_visible()
        expect(revoke).to_have_count(0)
        send("reload", "workspace_boundary_escape")
        print("Directory access passed on cold and warm sends, denied after revocation and reload")
        browser.close()
finally:
    case.doCleanups()
