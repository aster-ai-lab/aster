"""Check explicit Codex selection on an existing synthetic session through the production UI."""
import json
import os
from pathlib import Path
import subprocess
import time

from playwright.sync_api import expect, sync_playwright
from test_desktop_codex_probe import SESSION, fixture, write_rollout
from test_desktop_issue_replay import DesktopReplay
from toolchain import ROOT

def check(pinned):
    case = DesktopReplay()
    try:
        case.setUp()
        case.stream.close()
        case.stop_host(case.host)
        write_rollout(case.root, case.workspace)
        old, new = case.root / "older", case.root / "新版 Codex"
        old.mkdir()
        new.mkdir()
        first = fixture(old / "codex", compatible=True, pagination=False)
        second = fixture(new / "codex", compatible=True)
        case.env.update(PATH=os.pathsep.join([str(old), str(new)]), CODEX_HOME=str(case.root / ".codex"),
                        ASTER_WEB_ROOT=str(ROOT / "apps/desktop/apps/web/dist"))
        case.connect()
        host = Path(os.environ["ASTER_K_DESKTOP_HOST"])
        assert host.samefile(subprocess.check_output(["ps", "-p", str(case.host.pid), "-o", "comm="], text=True).strip())
        port = case.stream.getpeername()[1]
        with sync_playwright() as pw:
            browser = pw.chromium.launch(channel="chrome", headless=True)
            page = browser.new_page()
            try:
                page.goto(f"http://127.0.0.1:{port}/t/codex%3A{SESSION}?lang=en#token=codex-probe-token")
                more = page.get_by_role("button", name="More actions", exact=True)
                choose = page.get_by_role("menuitem", name="Choose Codex executable", exact=True)
                dialog = page.get_by_role("dialog")
                more.click()
                choose.click()
                expect(dialog.get_by_role("button").filter(has_text=str(first))).to_be_disabled(timeout=30000)
                compatible = dialog.get_by_role("button").filter(has_text=str(second))
                expect(compatible).to_be_enabled()
                compatible.click()
                expect(dialog).to_have_count(0)
                settings = case.rpc(case.stream, 2, "settings.get", {})["result"]
                assert settings["agents"]["codex"]["binaryPath"] == str(second)
                page.reload()
                more.click()
                choose.click()
                expect(compatible).to_have_attribute("aria-pressed", "true")
                dialog.get_by_role("button", name="Use automatic detection").click()
                expect(dialog).to_have_count(0)
                assert case.rpc(case.stream, 3, "settings.get", {})["result"]["agents"]["codex"]["binaryPath"] is None
                calls = [json.loads(line)["method"] for line in (case.root / "probe.log").read_text(encoding="utf-8").splitlines()]
                assert "thread/turns/list" in calls and "turn/start" not in calls and "thread/resume" not in calls
                print("Rejected incompatible Codex, selected compatible path, restored selection, reset without submitting a turn")
                if pinned:
                    settings["agents"]["codex"]["binaryPath"] = str(first)
                    assert "result" in case.rpc(case.stream, 4, "settings.update", {
                        "patch": {"agents": {"codex": settings["agents"]["codex"]}}})
                    page.reload()
                    rejected = case.rpc(case.stream, 5, "threads.send", {
                        "threadId": f"codex:{SESSION}", "content": [{"type": "text", "text": "invalid"}],
                        "codexCandidate": str(case.root / "unlisted")})
                    assert rejected["error"]["code"] == "candidate_not_selected", rejected
                composer = page.locator("textarea[data-composer]").first
                draft = "继续之前的会话 🌲"
                composer.fill(draft)
                composer.press("Enter")
                expect(compatible).to_be_enabled(timeout=20000)
                expect(compatible).to_contain_text("fixture-codex-1.2.3")
                compatible.click()
                expect(dialog).to_have_count(0)
                expect(composer).to_have_value(draft)
                log = case.root / "probe.log"
                def requests():
                    return [json.loads(line) for line in log.read_text(encoding="utf-8").splitlines()]
                assert all(r["method"] not in {"thread/resume", "turn/start"} for r in requests())
                composer.press("Enter")
                deadline = time.monotonic() + 15
                while time.monotonic() < deadline and not any(r["method"] == "turn/start" for r in requests()):
                    time.sleep(0.1)
                calls = requests()
                resumed, = [r["params"] for r in calls if r["method"] == "thread/resume"]
                sent, = [r["params"] for r in calls if r["method"] == "turn/start"]
                assert resumed["threadId"] == sent["threadId"] == SESSION
                assert sent["input"][0]["text"] == draft
                if pinned:
                    assert case.rpc(case.stream, 6, "settings.get", {})["result"]["agents"]["codex"]["binaryPath"] == str(first)
                print("Preserved the draft through selection and resumed the original session once on Enter")
            except Exception:
                print(page.locator("body").inner_text()[-700:])
                raise
            finally:
                browser.close()
    finally:
        case.doCleanups()


check(True)
check(False)
