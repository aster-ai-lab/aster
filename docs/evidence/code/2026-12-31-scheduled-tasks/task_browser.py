"""Review a bounded ACP draft in the production renderer and reopen its latest run."""
import os
from pathlib import Path
import subprocess
from urllib.parse import urlencode

from playwright.sync_api import expect, sync_playwright
from test_desktop_issue_replay import DesktopReplay
from tool_contracts import Playback, Spec

case = DesktopReplay()
try:
    case.setUp()
    case.stream.close()
    case.stop_host(case.host)
    case.env["ASTER_WEB_ROOT"] = str(Path(os.environ["ASTER_WEB_ROOT"]).resolve(strict=True))
    case.connect()
    agent = Path(case.env["ASTER_ACP_BIN"])
    host = Path(os.environ["ASTER_K_DESKTOP_HOST"])
    executable = subprocess.check_output(["ps", "-p", str(case.host.pid), "-o", "comm="], text=True).strip()
    assert host.samefile(executable)
    print("Host", host, "ACP", agent, flush=True)
    query = urlencode(dict(project=str(case.workspace), agent="aster", lang="en"))
    port = case.stream.getpeername()[1]
    with sync_playwright() as pw:
        browser = pw.chromium.launch(channel="chrome", headless=True)
        page = browser.new_page()
        errors = []
        page.on("pageerror", lambda exc: errors.append(type(exc).__name__))
        try:
            with page.expect_event("websocket"):
                page.goto(f"http://127.0.0.1:{port}/new?{query}#token=codex-probe-token")
            composer = page.locator("textarea[data-composer]").first
            previous_handler = case.model.RequestHandlerClass
            case.model.RequestHandlerClass = Playback
            case.model.sent, case.model.outputs, case.model.debug = 0, [], False
            case.model.active = Spec("draft", "draft_scheduled_task", {
                "title": "Water reminder", "prompt": "Drink water", "repeat": "interval", "expression": "30", "remainingRuns": 5,
            })
            composer.fill("Draft a water reminder")
            composer.press("Enter")
            review = page.get_by_role("button", name="Review task for a new chat", exact=True)
            expect(review).to_be_visible(timeout=20000)
            assert case.model.available
            assert case.rpc(case.stream, 7, "tasks", {"action": "list"})["result"]["tasks"] == []
            review.click()
            dialog = page.get_by_role("dialog")
            expect(dialog.get_by_text("Each run starts a new chat", exact=False)).to_be_visible()
            mode = dialog.get_by_role("button", name="Mode", exact=True)
            expect(mode).to_have_text("Normal")
            warning = dialog.get_by_text("YOLO skips approval prompts", exact=False)
            expect(warning).to_have_count(0)
            mode.click()
            page.get_by_role("menuitemradio", name="Full access (YOLO)", exact=True).click()
            expect(warning).to_be_visible()
            mode.click()
            page.get_by_role("menuitemradio", name="Normal", exact=True).click()
            expect(warning).to_have_count(0)
            count = dialog.get_by_role("textbox", name="Automatic runs remaining", exact=True)
            expect(count).to_have_value("5")
            count.fill("0")
            dialog.get_by_role("button", name="Save", exact=True).click()
            expect(dialog).to_be_visible()
            assert case.rpc(case.stream, 107, "tasks", {"action": "list"})["result"]["tasks"] == []
            count.fill("5")
            dialog.get_by_role("button", name="Save", exact=True).click()
            expect(dialog).to_have_count(0)
            saved, = case.rpc(case.stream, 8, "tasks", {"action": "list"})["result"]["tasks"]
            assert saved["remainingRuns"] == 5 and saved["nextRun"] > 0
            assert saved["prompt"] == "Drink water" and saved["draftSource"][1]
            assert saved["executionMode"] == "default" and saved["expression"] == "30"
            page.get_by_role("button", name="Delete", exact=True).first.click()
            expect(page.get_by_text("Water reminder", exact=True).last).to_be_visible()
            page.get_by_role("button", name="Delete", exact=True).last.click()
            expect(page.get_by_text("Water reminder", exact=True)).to_have_count(0)
            assert case.rpc(case.stream, 9, "tasks", {"action": "list"})["result"]["tasks"] == []
            print("Scheduled draft required review, described chat scope and YOLO, saved and deleted by ID")
            case.model.RequestHandlerClass = previous_handler
            manual = saved | {"id": "", "executionMode": "default", "paused": True, "cwd": ""}
            created = case.rpc(case.stream, 10, "tasks", {"action": "save", "task": manual})["result"]
            page.goto(f"http://127.0.0.1:{port}/tasks?lang=en#token=codex-probe-token")
            page.get_by_role("button", name="Run now", exact=True).click()
            latest = page.get_by_role("button", name="Open last chat", exact=True)
            expect(latest).to_be_visible(timeout=15000)
            record, = case.rpc(case.stream, 11, "tasks", {"action": "list"})["result"]["tasks"]
            assert record["remainingRuns"] == 5
            assert record["paused"] and record["runs"][0]["threadId"] == record["threadId"]
            latest.click()
            expect(page.get_by_text("Drink water", exact=True).last).to_be_visible(timeout=15000)
            assert case.rpc(case.stream, 12, "tasks", {"action": "delete", "id": created["savedId"]})["result"]["tasks"] == []
            print("Run now opened the latest task chat without resuming the paused schedule")
            assert not errors, errors
        finally:
            browser.close()
finally:
    case.doCleanups()
