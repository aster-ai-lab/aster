"""Exercise a new provider connection in the production renderer on a local fixture."""
import json
import os
from pathlib import Path
import subprocess

from playwright.sync_api import expect, sync_playwright
from test_desktop_providers import Connections
from tool_contracts import Playback
from toolchain import ROOT


class Catalog(Playback):
    def do_GET(self):
        self.server.lookups.append((self.path, self.headers.get("Authorization")))
        self.send_response(self.server.status)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(b'{"data":[{"id":"demo-coding"}]}')


test = Connections()
try:
    test.setUp()
    case = test
    case.env["ASTER_WEB_ROOT"] = str(ROOT / "apps/desktop/apps/web/dist")
    case.connect()
    host = Path(os.environ["ASTER_K_DESKTOP_HOST"])
    assert host.samefile(subprocess.check_output(["ps", "-p", str(case.process.pid), "-o", "comm="], text=True).strip())
    port = case.stream.getpeername()[1]
    case.model.RequestHandlerClass = Catalog
    case.model.lookups = []
    case.model.status = 200
    with sync_playwright() as pw:
        browser = pw.chromium.launch(channel="chrome", headless=True)
        page = browser.new_page()
        try:
            page.goto(f"http://127.0.0.1:{port}/settings/models?lang=en#token=test-history")
            page.get_by_role("button", name="Add connection", exact=True).click()
            dialog = page.get_by_role("dialog")
            endpoint = dialog.get_by_label("API base URL", exact=True)
            key = dialog.locator('input[name="apiKey"]')
            dialog.get_by_label("Provider ID", exact=True).fill("sample")
            dialog.get_by_role("button", name="Kimi Coding Plan", exact=True).click()
            expect(endpoint).to_have_value("https://api.kimi.com/coding/v1")
            url = f"http://127.0.0.1:{case.model.server_port}/coding/v1"
            endpoint.fill(url)
            key.fill(test.secret)
            key.blur()
            choice = dialog.get_by_role("checkbox", name="demo-coding", exact=True)
            expect(choice).to_be_visible(timeout=15000)
            case.model.status = 401
            refresh = dialog.get_by_role("button", name="Test connection and refresh models", exact=True)
            refresh.click()
            expect(dialog.get_by_text("Check the API key for this endpoint.")).to_be_visible(timeout=15000)
            expect(choice).to_have_count(0)
            dialog.get_by_role("button", name="Moonshot API", exact=True).click()
            expect(endpoint).to_have_value("https://api.moonshot.cn/v1")
            expect(key).to_have_value("")
            expect(refresh).to_be_disabled()
            case.model.status = 200
            endpoint.fill(url)
            key.fill(test.secret)
            refresh.click()
            choice.click()
            expect(choice).to_be_checked()
            assert case.model.lookups == [("/coding/v1/models", "Bearer " + test.secret)] * 3
            dialog.get_by_role("button", name="Save and enable", exact=True).click()
            expect(dialog).to_have_count(0, timeout=15000)
            record, = test.provider_action("list")["result"]
            provider = record["provider"]
            assert provider["models"] == ["demo-coding"] and provider["endpoint"] == url
            assert provider["credential"] in test.saved
            page.reload()
            expect(page.get_by_text("demo-coding", exact=True).first).to_be_visible(timeout=15000)
            page.get_by_text("demo-coding", exact=True).first.click()
            context = dialog.locator('input[name="context"]')
            output = dialog.locator('input[name="output"]')
            expect(context).to_be_visible()
            context.fill("-1")
            assert not context.evaluate("(element) => element.checkValidity()")
            context.fill("0")
            assert context.evaluate("(element) => element.checkValidity()"), "zero context rejected by editor"
            output.fill("0")
            assert output.evaluate("(element) => element.checkValidity()"), "zero output rejected by editor"
            dialog.get_by_role("button", name="Save", exact=True).click()
            expect(dialog).to_have_count(0, timeout=15000)
            saved, = test.provider_action("list")["result"]
            limits = saved["provider"]["modelSettings"]["demo-coding"]
            assert limits["context"] == 0 and limits["output"] == 0
            page.reload()
            expect(page.get_by_text("demo-coding", exact=True).first).to_be_visible(timeout=15000)
            print("Zero limits saved through the model editor and restored after reload")
            assert test.provider_action("remove", id=provider["id"])["result"] == []
            assert not test.saved
            case.model.status = 403
            page.reload()
            page.get_by_role("button", name="Add connection", exact=True).click()
            dialog.get_by_label("Provider ID", exact=True).fill("manual")
            endpoint.fill(url)
            key.fill(test.secret)
            key.blur()
            expect(dialog.get_by_text("This account cannot list models. Enter a model ID manually.")).to_be_visible(timeout=15000)
            model = dialog.get_by_label("Model ID 1", exact=True)
            if not model.count():
                dialog.get_by_role("button", name="Add model", exact=True).click()
            model.fill("manual-model")
            dialog.get_by_role("button", name="Save and enable", exact=True).click()
            expect(dialog).to_have_count(0, timeout=15000)
            manual, = test.provider_action("list")["result"]
            assert manual["provider"]["models"] == ["manual-model"]
            assert test.provider_action("remove", id="manual")["result"] == []
            assert not test.saved
            print("Manual model entry after a 403 succeeded")
            print("Plan switch, automatic discovery, refresh, invalid key, re-entry, selection, save, reload and removal passed")
        except Exception:
            print(page.locator("body").inner_text()[-850:].replace(test.secret, "[redacted]"))
            raise
        finally:
            browser.close()
finally:
    test.doCleanups()
