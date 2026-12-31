"""Exercise startup repair through the production renderer and a loopback model."""
import os
from pathlib import Path
import subprocess

from playwright.sync_api import expect, sync_playwright
from test_desktop_providers import ProviderCase
from toolchain import ROOT

case = ProviderCase()
try:
    case.setUp()
    path = Path(case.env["ASTER_CONFIG"])
    original = ('default_model="local/removed"\nproviders "local" { api_key="fixture-private" '
                f'base_url="http://127.0.0.1:{case.model.server_port}/v1" models "first" {{}} models "second" {{}} }}\n')
    path.write_text(original, encoding="utf-8")
    case.env["ASTER_WEB_ROOT"] = str(ROOT / "apps/desktop/apps/web/dist")
    case.connect()
    host = Path(os.environ["ASTER_K_DESKTOP_HOST"])
    assert host.samefile(subprocess.check_output(["ps", "-p", str(case.process.pid), "-o", "comm="], text=True).strip())
    port = case.stream.getpeername()[1]
    with sync_playwright() as pw:
        browser = pw.chromium.launch(channel="chrome", headless=True)
        page = browser.new_page()
        try:
            page.goto(f"http://127.0.0.1:{port}/settings/models?lang=en#token=test-history")
            error = page.get_by_text("default_model is not declared: local/removed", exact=True)
            expect(error).to_be_visible(timeout=15000)
            assert "fixture-private" not in page.locator("body").inner_text()
            page.get_by_role("button", name="Select models", exact=True).click(timeout=7000)
            page.get_by_role("menuitemradio", name="local/second", exact=True).click(timeout=7000)
            repair = page.get_by_role("button", name="Repair startup model", exact=True)
            repair.click()
            expect(repair).to_have_count(0, timeout=15000)
            page.reload()
            expect(page.get_by_role("heading", name="Models", exact=True)).to_be_visible()
            expect(error).to_have_count(0)
        except Exception:
            print(page.locator("body").inner_text()[-800:].replace("fixture-private", "[redacted]"))
            raise
        finally:
            browser.close()
    case.connect()
    case.send("Test startup")
    assert case.model.requests[-1]["model"] == "second"
    assert path.read_text(encoding="utf-8") == original
    print("Repaired via settings, restarted, requested second and preserved original file")
finally:
    case.doCleanups()
