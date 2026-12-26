"""Headless ACP host + freshly built renderer. Never selects or invokes an imported account."""
from pathlib import Path
import hashlib, json, os, shutil, sys, tempfile
from playwright.sync_api import sync_playwright, expect
from task419 import browser_host
from toolchain import sha

base=Path(os.environ["ISSUE_BUILD"]).resolve()
app=sys.argv[1]
assert app in {"desktop","work"}
host=Path("apps",app,"target/debug/aster-client").resolve(strict=True)
web=base/("render-"+app)
acp=Path(os.environ["TEST_ACP"]).resolve(strict=True)
print("artifacts",app,sha(host),sha(web/"index.html"),sha(acp))
def source(page, name):
    return page.get_by_role("listitem").filter(has_text=f"Imported {name} account")
def switch(page, name):
    return page.get_by_role("switch",name=name,exact=True)
def check_layout(page):
    assert page.evaluate("document.documentElement.scrollWidth <= window.innerWidth")
    for row in page.get_by_role("listitem").filter(has_text="Imported").all():
        assert row.evaluate("el => el.clientWidth >= el.scrollWidth")
def check_grants(page):
    expect(source(page,"Cursor")).to_contain_text("Models · 2")
    expect(source(page,"Quark")).to_contain_text("Models · 1")
    expect(source(page,"Grok")).to_have_count(0)
    expect(switch(page,"Quark")).to_have_count(0)
    for account in ("Codex","Cursor","Grok"):
        expect(switch(page,account)).not_to_be_checked()
    assert "fixture-synthetic-token" not in page.locator("body").inner_text()
    check_layout(page)
def check_windows(page, deny, errors):
    from urllib.parse import urlsplit
    origin=urlsplit(page.url).netloc
    page.context.route("**/*", lambda r: r.continue_() if urlsplit(r.request.url).netloc==origin else r.abort())
    with page.expect_popup(timeout=5000) as popup:
        page.evaluate("window.open(location.href, '_blank') && true")
    other=popup.value
    other.on("pageerror", lambda _: errors.append("pageerror"))
    try:
        other.get_by_role("button",name="Subscription accounts",exact=True).click(timeout=16000)
        mirror=switch(other,"Block all account imports")
        expect(mirror).to_be_enabled()
        check_grants(other)
        for editing in (False,True):
            if editing:
                other.get_by_role("button",name="Add provider",exact=True).click()
                field=other.get_by_placeholder("my-provider",exact=True)
                field.fill("unsaved-provider")
            page.bring_to_front()
            deny.click()
            expect(deny).to_be_checked()
            expect(deny).to_be_enabled()
            for name in ("Cursor","Quark"): expect(source(page,name)).to_have_count(0)
            other.bring_to_front()
            if editing:
                expect(field).to_have_value("unsaved-provider")
                other.get_by_role("button",name="Cancel",exact=True).click()
            expect(mirror).to_be_checked(timeout=6000)
            expect(mirror).to_be_enabled()
            for name in ("Cursor","Quark"): expect(source(other,name)).to_have_count(0)
            for name in ("Codex","Cursor","Grok"): expect(switch(other,name)).to_be_disabled()
            page.bring_to_front()
            deny.click()
            expect(deny).not_to_be_checked()
            expect(deny).to_be_enabled()
            check_grants(page)
            other.bring_to_front()
            expect(mirror).not_to_be_checked(timeout=6000)
            expect(mirror).to_be_enabled()
            check_grants(other)
            print("PASS second window block / restore" + (" with unsaved draft" if editing else ""))
    finally:
        other.close()
with tempfile.TemporaryDirectory(prefix="ui410-") as tmp:
    home=Path(tmp).resolve()
    project=home/"project"
    profile=home/"profile"
    fixture=home/"fixture"
    for directory in (fixture, profile, project): directory.mkdir()
    (fixture/"cli-config.json").write_text(json.dumps(dict(authInfo={"email":"dummy@example.invalid","authId":"fixture","userId":"fixture"})))
    (fixture/"models").write_text("Available models\n\nauto - Auto (current, default)\ncomposer-2.5 - Composer 2.5\n")
    (fixture/"token").write_text("fixture-synthetic-token")
    before={f.name:sha(f) for f in fixture.iterdir()}
    acl=home/"config.acl"
    acl.write_text('''default_model = "mock/previous"
import_accounts = ["cursor", "quark"]
project_doc_max_bytes = 0
memory { llm_extraction = false }
providers "mock" {
 protocol = "openai"
 base_url = "http://127.0.0.1:9/v1"
 api_key = "local-only-fixture"
 models "previous" {}
}
providers "grok" {
 protocol = "openai"
 base_url = "http://127.0.0.1:9/v1"
 api_key = "local-only-fixture"
 models "manual" {}
}
''')
    config_hash=sha(acl)
    shutil.copyfile(acl,profile/"towork.acl")
    env=dict(PATH=f"{acp.parent}:/usr/bin:/bin",HOME=str(home),TMPDIR=str(home),LANG="en_US.UTF-8",
        ASTER_HOME=str(profile),TOWORK_HOME=str(profile),ASTER_STATE_HOME=str(home/".state"),
        ASTER_LOG_DIR=str(home/"logs"),ASTER_CONFIG=str(acl),ASTER_WEB_DIR=str(web),TOWORK_WEB_DIR=str(web),
        ASTER_CURSOR_HOME=str(fixture),ASTER_CURSOR_TOKEN_FILE=str(fixture/"token"),ASTER_CURSOR_MODELS_FILE=str(fixture/"models"),
        ASTER_QUARK_CDP_URL="http://127.0.0.1:9",ASTER_DISABLE_CODEX_ACCOUNT="1",ASTER_DISABLE_GROK_ACCOUNT="1")
    errors=[]
    with sync_playwright() as pw:
        browser=pw.chromium.launch(headless=True)
        expect.set_options(timeout=16000)
        try:
            for restart in (False,True):
                with browser_host(host,project,env,browser,"/settings/models",errors) as (page,proc):
                    button=page.get_by_role("button",name="Subscription accounts",exact=True)
                    button.click(timeout=16000)
                    deny=switch(page,"Block all account imports")
                    expect(deny).to_be_enabled()
                    if not restart:
                        check_grants(page)
                        print("ACL Cursor 2 / Quark 1, configured Grok excluded, switches off")
                        check_windows(page,deny,errors)
                        button.scroll_into_view_if_needed()
                        page.screenshot(path=base/f"{app}-wide.png")
                        page.set_viewport_size({"width":390,"height":854})
                        check_grants(page)
                        source(page,"Quark").scroll_into_view_if_needed()
                        page.screenshot(path=base/f"{app}-narrow.png")
                        search=page.get_by_role("searchbox",name="Search accounts")
                        search.fill("Quark",timeout=5000)
                        expect(source(page,"Cursor")).to_have_count(0)
                        expect(source(page,"Quark")).to_contain_text("Models · 1")
                        expect(switch(page,"Cursor")).to_have_count(0)
                        search.fill("")
                        check_grants(page)
                        page.set_viewport_size({"width":1440,"height":940})
                        deny.click()
                    expect(deny).to_be_checked()
                    expect(deny).to_be_enabled()
                    for name in ("Cursor","Quark","Grok"): expect(source(page,name)).to_have_count(0)
                    for name in ("Cursor","Codex","Grok"): expect(switch(page,name)).to_be_disabled()
                    check_layout(page)
                    print("deny respected after", "restart" if restart else "toggle")
                    if restart:
                        deny.click()
                        expect(deny).not_to_be_checked()
                        expect(deny).to_be_enabled()
                        check_grants(page)
                        print("restored trusted ACL with all CLI switches off")
        finally:
            browser.close()
    assert not errors,errors
    assert {f.name:sha(f) for f in fixture.iterdir()}==before
    assert sha(acl)==config_hash
    print("PASS",app)
