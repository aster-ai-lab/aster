"""Select a local MCP server through the production renderer, without public servers."""
import json
import os
from pathlib import Path
import subprocess
import sys

from playwright.sync_api import expect, sync_playwright
from test_desktop_issue_replay import DesktopReplay
from tool_contracts import Playback, Spec
from toolchain import ROOT

case = DesktopReplay()
try:
    case.setUp()
    case.stream.close()
    case.stop_host(case.host)
    web_root = os.environ.get("ASTER_WEB_ROOT")
    case.env["ASTER_WEB_ROOT"] = str(Path(web_root).resolve(strict=True) if web_root else ROOT / "apps/desktop/apps/web/dist")
    case.connect()
    assert "result" in case.rpc(case.stream, 10, "projects.add", {"path": str(case.workspace)})
    peer = case.connector_peer()
    case.model.RequestHandlerClass = Playback
    case.model.active = Spec("selected", "mcp__lab__probe", {})
    case.model.sent, case.model.outputs, case.model.debug = 0, [], False
    executable = subprocess.check_output(["ps", "-p", str(case.host.pid), "-o", "comm="], text=True).strip()
    assert Path(os.environ["ASTER_K_DESKTOP_HOST"]).samefile(executable)
    port = case.stream.getpeername()[1]
    with sync_playwright() as pw:
        browser = pw.chromium.launch(channel="chrome", headless=True)
        page = browser.new_page()
        errors = []
        page.on("pageerror", lambda e: errors.append(str(e)))
        page.set_default_timeout(15000)
        url = f"http://127.0.0.1:{port}/connectors?lang=en#token=codex-probe-token"
        try:
            page.goto(url)
            page.get_by_role("button", name="Create", exact=True).click()
            page.get_by_role("menuitem", name="Import JSON", exact=True).click()
            page.get_by_label("JSON", exact=True).fill(json.dumps({"mcpServers": {
                "lab": {"command": sys.executable, "args": [str(peer)]},
                "offline": {"command": "missing-aster-mcp-fixture"},
            }}))
            page.get_by_role("button", name="Install", exact=True).click()
            lab = page.get_by_text("lab", exact=True).first
            expect(lab).to_be_visible(timeout=15000)
            page.reload()
            lab.click()
            use = page.get_by_role("button", name="Use in chat", exact=True)
            use.click()
            expect(page.get_by_text("MCP · lab", exact=True)).to_be_visible(timeout=15000)
            assert not peer.with_suffix(".calls").exists()
            composer = page.locator("textarea[data-composer]").first
            composer.fill("Check this connector")
            page.get_by_role("button", name="Send", exact=True).click()
            expect(page.get_by_text("RECORDED", exact=True).last).to_be_visible(timeout=30000)
            assert case.model.available and "connector-reply" in "".join(case.model.outputs)
            assert "tools/call" in peer.with_suffix(".calls").read_text()
            print("Installed locally, reopened, selected and called the named MCP tool", flush=True)
            page.goto(url)
            page.get_by_text("offline", exact=True).first.click()
            use.click()
            expect(page.get_by_text("MCP · offline", exact=True)).to_be_visible(timeout=15000)
            sent = case.model.sent
            composer.fill("Check missing connector")
            page.get_by_role("button", name="Send", exact=True).click()
            expect(page.get_by_text("mcp_spawn_failed", exact=False).first).to_be_visible(timeout=30000)
            assert case.model.sent == sent
            assert not errors, errors
            print("Missing executable surfaced in chat before model invocation")
        except Exception:
            print(page.locator("body").inner_text()[-850:], errors)
            raise
        finally:
            browser.close()
finally:
    case.doCleanups()
