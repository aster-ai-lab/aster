"""Check client access, account refresh and CodeBuddy detection in the production renderer."""
import json
import os
import shlex
from pathlib import Path
import subprocess
import sys

from playwright.sync_api import expect, sync_playwright
from test_desktop_issue_replay import DesktopReplay
from toolchain import ROOT

case = DesktopReplay()
try:
    case.setUp()
    home = case.codex_home(imported=False)
    (home / "models_cache.json").write_text(json.dumps({
        "client_version": "0.180.0-alpha.5.1", "models": [{"slug": "browser-demo"}],
    }), encoding="utf-8")
    cursor_home = case.root / "Cursor 测试"
    cursor_home.mkdir()
    token = cursor_home / "token"
    catalog = cursor_home / "catalog"
    case.env.update(ASTER_DISABLE_CURSOR_ACCOUNT="0", ASTER_CURSOR_HOME=str(cursor_home),
                    ASTER_CURSOR_TOKEN_FILE=str(token), ASTER_CURSOR_MODELS_FILE=str(catalog))
    detected_codex = case.root / "Codex 旧版" / "codex"
    detected_codex.parent.mkdir()
    detected_codex.write_text(
        f"#!{sys.executable}\nimport sys\nassert sys.argv[1:] == ['--version']\nprint('codex-cli 0.144.5')\n",
        encoding="utf-8")
    detected_codex.chmod(0o700)
    case.env["PATH"] = os.pathsep.join([str(detected_codex.parent), case.env.get("PATH", os.defpath)])
    case.env["ASTER_WEB_ROOT"] = str(ROOT / "apps/desktop/apps/web/dist")
    buddy = case.root / "CodeBuddy 测试"
    launches = case.root / "buddy-launches"
    buddy.write_text(f"#!/bin/sh\necho probe >> {shlex.quote(str(launches))}\nexit 1\n", encoding="utf-8")
    buddy.chmod(0o700)
    case.env["ASTER_CODEBUDDY_BIN"] = str(buddy)
    case.connect()
    host = Path(os.environ["ASTER_K_DESKTOP_HOST"])
    executable = subprocess.check_output(["ps", "-p", str(case.host.pid), "-o", "comm="], text=True).strip()
    assert host.samefile(executable)
    port = case.stream.getpeername()[1]
    with sync_playwright() as pw:
        browser = pw.chromium.launch(channel="chrome", headless=True)
        page = browser.new_page()
        errors = []
        page.on("pageerror", lambda exc: errors.append(type(exc).__name__))
        try:
            page.goto(f"http://127.0.0.1:{port}/settings/models?lang=en#token=codex-probe-token")
            isolation = page.get_by_role("switch", name="Strict isolation", exact=True)
            expect(isolation).not_to_be_checked(timeout=15000)
            imported = page.get_by_role("listitem").filter(has_text="Imported Codex account")
            subscriptions = page.get_by_role("button", name="Subscription accounts", exact=True)
            expect(subscriptions).to_be_visible(timeout=15000)
            subscriptions.click()
            codex = page.get_by_role("switch", name="Codex", exact=True)
            expect(codex).not_to_be_checked()
            expect(imported).to_have_count(0)
            codex.click()
            expect(codex).to_be_checked(timeout=15000)
            expect(imported).to_be_visible(timeout=15000)
            expect(imported).to_contain_text("Models · 1")
            expect(page.get_by_text("Update Codex", exact=False)).to_have_count(0)
            codex.click()
            expect(codex).not_to_be_checked(timeout=15000)
            expect(imported).to_have_count(0)
            codex.click()
            expect(imported).to_be_visible(timeout=15000)
            print("Desktop account import switch removed and restored the Codex model")
            version = page.get_by_role("textbox", name="Codex model list version", exact=True)
            expect(version).to_be_visible()
            panel = version.locator("xpath=ancestor::form[1]")
            for width in (320, 1440):
                page.set_viewport_size({"width": width, "height": 844})
                assert panel.evaluate("el => el.scrollWidth <= el.clientWidth + 1")
            cache = home / "models_cache.json"
            older = json.dumps({"client_version": "0.144.5", "models": [{"slug": "old1"}, {"slug": "old2"}]})
            cache.write_text(older, encoding="utf-8")
            panel.get_by_role("button", name="Refresh").click()
            expect(imported).to_contain_text("Models · 1")
            panel.get_by_role("button", name="Detect Codex versions").click()
            detected = panel.get_by_role("button").filter(has_text=str(detected_codex))
            expect(detected).to_contain_text("0.144.5", timeout=20000)
            detected.click()
            expect(version).to_have_value("0.144.5")
            assert cache.read_text(encoding="utf-8") == older
            panel.get_by_role("button", name="Save").click()
            expect(imported).to_contain_text("Models · 2", timeout=15000)
            page.reload()
            expect(subscriptions).to_be_visible(timeout=15000)
            if subscriptions.get_attribute("aria-expanded") == "false":
                subscriptions.click()
            expect(version).to_have_value("0.144.5")
            older = json.dumps({"client_version": "0.144.5", "models": [{"slug": f"old{i}"} for i in range(3)]})
            cache.write_text(older, encoding="utf-8")
            panel.get_by_role("button", name="Refresh").click()
            expect(imported).to_contain_text("Models · 3", timeout=15000)
            warning = page.get_by_text("The local Codex list has lost models.", exact=False)
            expect(warning).to_have_count(0)
            older = json.dumps({"client_version": "0.144.5", "models": [{"slug": "old1"}]})
            cache.write_text(older, encoding="utf-8")
            panel.get_by_role("button", name="Refresh").click()
            expect(imported).to_contain_text("Models · 1", timeout=15000)
            expect(warning).to_be_visible()
            version.fill("")
            panel.get_by_role("button", name="Save").click()
            expect(page.get_by_role("button", name="browser-demo codex")).to_be_visible(timeout=15000)
            expect(imported).to_contain_text("Models · 1", timeout=15000)
            expect(warning).to_have_count(0)
            assert cache.read_text(encoding="utf-8") == older
            print("Codex version pin survived reload, clearing restored the newest snapshot")
            cursor = page.get_by_role("switch", name="Cursor", exact=True)
            cursor.click()
            diagnostic = page.get_by_text("Cursor · Sign in to the client and refresh models.", exact=True)
            expect(diagnostic).to_be_visible(timeout=15000)
            (cursor_home / "cli-config.json").write_text('{"authInfo":{"email":"dummy@example.invalid"}}', encoding="utf-8")
            token.write_text("dummy-cursor-sentinel", encoding="utf-8")
            refresh = page.get_by_role("button", name="Refresh", exact=True).first
            refresh.click()
            unavailable = page.get_by_text("Cursor · Could not load the model list.", exact=False)
            expect(unavailable).to_be_visible(timeout=15000)
            catalog.write_text("Available models\n\nsample - Sample\n", encoding="utf-8")
            refresh.click()
            cursor_models = page.get_by_role("listitem").filter(has_text="Imported Cursor account")
            expect(cursor_models).to_contain_text("Models · 1", timeout=15000)
            expect(unavailable).to_have_count(0)
            expect(page.get_by_text("dummy-cursor-sentinel", exact=False)).to_have_count(0)
            expect(page.get_by_text("dummy@example.invalid", exact=False)).to_have_count(0)
            cursor.click()
            expect(cursor).not_to_be_checked(timeout=15000)
            expect(diagnostic).to_have_count(0)
            expect(cursor_models).to_have_count(0)
            assert not launches.exists(), "Account changes launched an unrelated external harness"
            print("Cursor credentials, missing catalog, refresh and removal checked without launching CodeBuddy")
            page.get_by_text("Client permissions", exact=True).click()
            page.get_by_role("button", name="Codex · Start with all off", exact=True).click()
            grants = [page.get_by_role("switch", name="Codex · " + name, exact=True)
                      for name in ["Account import", "History", "Skills", "Run agent"]]
            expect(imported).to_have_count(0)
            for switch in grants:
                expect(switch).not_to_be_checked()
            grants[2].click()
            expect(grants[2]).to_be_checked()
            for index in (0, 1, 3):
                expect(grants[index]).not_to_be_checked()
            page.reload()
            page.get_by_text("Client permissions", exact=True).click()
            subscriptions.click()
            expect(grants[2]).to_be_checked()
            grants[0].click()
            expect(imported).to_be_visible(timeout=15000)
            page.get_by_role("button", name="Codex · Revoke all", exact=True).click()
            for switch in grants:
                expect(switch).not_to_be_checked()
            expect(imported).to_have_count(0)
            grants[0].click()
            expect(imported).to_be_visible(timeout=15000)
            print("Independent client grants, skill-only reload, import and revoke all verified")
            isolation.click(timeout=15000)
            expect(isolation).to_be_checked(timeout=15000)
            expect(imported).to_have_count(0)
            assert case.rpc(case.stream, 3, "settings.get", {})["result"]["strictIsolation"]
            page.reload()
            expect(isolation).to_be_checked(timeout=15000)
            assert not errors, errors
            print("Strict isolation saved through the renderer and restored on reload")
            page.goto(f"http://127.0.0.1:{port}/settings/agents?lang=en#token=codex-probe-token")
            card = page.get_by_text("CodeBuddy 测试", exact=False).first.locator("../..")
            expect(card).to_be_visible(timeout=15000)
            expect(card.get_by_text("Sign-in unverified", exact=True)).to_be_visible()
            page.get_by_role("button", name="Detect again", exact=True).click()
            expect(card.get_by_text("CodeBuddy ACP initialize failed.", exact=False)).to_be_visible(timeout=15000)
            for width in (1440, 320):
                page.set_viewport_size({"width": width, "height": 844})
                expect(card).to_be_visible()
                assert card.evaluate("el => el.scrollWidth <= el.clientWidth + 1")
            assert not errors, errors
            print("CodeBuddy failed initialization separately from sign-in status at 1440 and 320 px")
            page.set_viewport_size({"width": 1440, "height": 844})
            override = case.root / "CodeBuddy 固定"
            override.write_text(
                f"#!{sys.executable}\n"
                "import json,sys\n"
                "request = json.loads(sys.stdin.readline())\n"
                "assert request['method'] == 'initialize' and sys.argv[1:] == ['--acp']\n"
                "agent = dict(name='codebuddy', version='2.181.0')\n"
                "result = dict(protocolVersion=1, agentInfo=agent)\n"
                "print(json.dumps(dict(jsonrpc='2.0', id=request['id'], result=result)), flush=True)\n",
                encoding="utf-8")
            override.chmod(0o700)
            settings = card.locator("..")
            settings.get_by_role("button", name="Binary override", exact=False).click()
            field = page.get_by_role("textbox", name="Binary override", exact=True)
            field.fill(str(override))
            page.get_by_role("button", name="Save", exact=True).click()
            expect(page.get_by_text(str(override), exact=True)).to_be_visible(timeout=15000)
            expect(page.get_by_text("2.181.0", exact=True)).to_be_visible(timeout=15000)
            expect(page.get_by_text("CodeBuddy ACP initialize failed.", exact=False)).to_have_count(0)
            page.reload()
            expect(page.get_by_text(str(override), exact=True)).to_be_visible(timeout=15000)
            assert case.rpc(case.stream, 4, "settings.get", {})["result"]["agents"]["codebuddy"]["binaryPath"] == str(override)
            assert not errors, errors
            print("Saved a harness executable with a UTF-8 path and verified refresh and reload")
        except Exception:
            page.screenshot(path=str(ROOT / "target/issues-browser-failure.png"))
            raise
        finally:
            browser.close()
finally:
    case.doCleanups()
