"""Verify invalid model limits are diagnosed without offering startup repair."""
import os
from pathlib import Path
import subprocess

from playwright.sync_api import expect, sync_playwright
from test_desktop_providers import ProviderCase
from toolchain import ROOT

case = ProviderCase()
try:
    case.setUp()
    case.env["ASTER_WEB_ROOT"] = str(ROOT / "apps/desktop/apps/web/dist")
    case.connect()
    host = Path(os.environ["ASTER_K_DESKTOP_HOST"])
    assert host.samefile(subprocess.check_output(["ps", "-p", str(case.process.pid), "-o", "comm="], text=True).strip())
    port = case.stream.getpeername()[1]
    with sync_playwright() as pw:
        browser = pw.chromium.launch(channel="chrome", headless=True)
        page = browser.new_page()
        try:
            config = Path(case.env["ASTER_CONFIG"])
            acl = ('default_model="local/base"\nproviders "local" { api_key="private-fixture" '
                   'base_url="http://127.0.0.1:9/v1" models "base" {} '
                   'models "extra" { limit = { context = -1, output = 0 } } }\n')
            config.write_text(acl, encoding="utf-8")
            url = f"http://127.0.0.1:{port}/settings/models?lang=en#token=test-history"
            page.goto(url)
            message = page.get_by_text("Invalid limit.context for model local/extra", exact=False)
            expect(message.first).to_be_visible(timeout=15000)
            expect(message.first).to_contain_text(config.name)
            expect(page.get_by_text("Repair startup model", exact=True)).to_have_count(0)
            assert "private-fixture" not in page.locator("body").inner_text()
            print("Specific visible model error with no repair prompt")
            expect(page.get_by_text("Update Codex", exact=False)).to_have_count(0)
            page.goto(url.replace("/settings/models", "/settings/agents"))
            details = page.get_by_text("Aster failed to start", exact=True)
            expect(details).to_be_visible(timeout=15000)
            details.click()
            expect(message.first).to_be_visible()
            expect(message.first).to_contain_text(config.name)
            assert "private-fixture" not in page.locator("body").inner_text()
            print("Agents displays the same diagnostic")
            config.write_text(acl.replace("context = -1", "context = 0"), encoding="utf-8")
            page.reload()
            expect(page.get_by_role("button", name="Detect again", exact=True)).to_be_visible(timeout=15000)
            expect(details).to_have_count(0)
            page.goto(url)
            expect(page.get_by_role("heading", name="Models", exact=True)).to_be_visible(timeout=15000)
            expect(details).to_have_count(0)
            expect(page.get_by_text("Update Codex", exact=False)).to_have_count(0)
            print("Startup diagnostic cleared after correcting the limit to zero")
        finally:
            browser.close()
finally:
    case.doCleanups()
