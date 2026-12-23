"""Replay a corrected form, a cancellation and a gateway restart on each real client."""
import json
import os
import runpy
import signal
import subprocess
import sys
import tempfile
import threading
import time
from contextlib import ExitStack
from http.server import ThreadingHTTPServer
from pathlib import Path
from urllib.parse import quote, urlsplit

from playwright.sync_api import sync_playwright

fixtures = runpy.run_path(str(Path(__file__).resolve().parents[1] / "2026-12-23-e2e-interaction/run.py"))
steps, calls = fixtures["STEPS"], fixtures["calls"]
steps.clear()
steps.update({
    "formSubmit": [
        ("ask_user_form", {"form": '{"title":"Details","fields":[]}'}),
        ("ask_user_form", {"prompt":"行业方案", "form":json.dumps({
            "root":"方案","state":{"form":{"count":1,"name":"","ready":False}}
        })}),
    ],
    "formCancel": [("ask_user_form", {"prompt":"确认", "form":json.dumps({
        "root":"x","elements":{"x":{"type":"Input","props":{"label":"姓名","value":{"$bindState":"/form/name"}}}},
        "state":{"form":{"name":""}}
    })})],
    "writeRestart": [("write", {"file_path":"方案.txt", "content":"single write"})],
    "writeOffline": [("write", {"file_path":"离线.txt", "content":"offline"})],
})


steps["formExpire"] = steps["formCancel"]


def listen(stack, port):
    server = stack.enter_context(ThreadingHTTPServer(("127.0.0.1",port),fixtures["Relay"]))
    threading.Thread(target=server.serve_forever,daemon=True).start()
    stack.callback(server.shutdown)
    return server


def exercise(page, origin, project, server, stack):
    def rpc(method, **params):
        return page.evaluate(fixtures["RPC"], [method, params])

    def start(case):
        result = rpc("threads.start", agentId="aster", cwd=str(project),
                     content=[{"type":"text","text":case}], options={})
        thread = result["thread"]["id"]
        page.goto(origin+"/t/"+quote(thread,safe=""))
        return thread

    page.wait_for_function("!!sessionStorage.getItem('aster:session')")
    assert any(a["id"]=="aster" and a["installed"] for a in rpc("agents.list")["agents"])
    start("formSubmit")
    fields = page.locator("fieldset")
    fields.nth(0).locator("input").fill("2.5")
    fields.nth(1).locator("input").fill("工业 AI")
    fields.nth(2).get_by_role("button",name="true",exact=True).click()
    page.locator('form:has(fieldset) button[type="submit"]').click()
    page.get_by_text("Done formSubmit step 2.",exact=False).first.wait_for()
    _, error, answer = calls["formSubmit"]
    assert "expected root/elements/state" in error and "state" in error and "e.g." in error
    code, payload = answer.split("\n",1)
    assert code == "Tool exit code: 0"
    result = json.loads(payload)
    assert result["values"] == {"name":"工业 AI","count":2.5,"ready":True}
    assert result["values"]["ready"] is True and result["permission_grant"] is False
    print("PASS corrected form and typed submit",flush=True)
    start("formCancel")
    page.locator("form:has(fieldset)").get_by_role("button",name="Dismiss",exact=True).click()
    page.get_by_text("Done formCancel step 1.",exact=False).first.wait_for()
    assert "cancelled" in calls["formCancel"][1], calls["formCancel"][1]
    print("PASS full form cancel",flush=True)

    assert rpc("settings.update",patch={"confirmationTimeoutSecs":10})["confirmationTimeoutSecs"] == 10
    expiring = start("formExpire")
    page.locator("form:has(fieldset)").wait_for()
    page.get_by_text("Done formExpire step 1.",exact=False).first.wait_for(timeout=24000)
    request, = [i for i in rpc("threads.open",threadId=expiring)["items"] if i["type"] == "request"]
    assert request["timedOut"]["reason"] == "form_timeout"
    assert request["resolution"]["type"] == "cancelled"
    assert "timed out" in calls["formExpire"][1]
    assert rpc("settings.update",patch={"confirmationTimeoutSecs":1800})["confirmationTimeoutSecs"] == 1800
    print("PASS form timeout",flush=True)

    for case, name in [("writeRestart","方案.txt"),("writeOffline","离线.txt")]:
        thread = start(case)
        allow = page.get_by_role("button",name="Yes, proceed",exact=True).first
        allow.wait_for()
        server.shutdown()
        server.server_close()
        allow.click()
        file = project / name
        end = time.monotonic()+10
        while time.monotonic()<end:
            items = rpc("threads.open",threadId=thread)["items"]
            if any(i["type"]=="tool_call" and i["status"]=="completed" for i in items):
                break
            page.wait_for_timeout(20)
        else:
            raise AssertionError("No completed write")
        assert file.read_text(encoding="utf-8").strip() == steps[case][0][1]["content"]
        stamp = file.stat().st_mtime_ns
        if case == "writeRestart":
            page.wait_for_timeout(450)
            server = listen(stack,server.server_port)
            page.get_by_text("Done writeRestart step 1.",exact=False).first.wait_for()
            assert len(calls[case]) == 2
        else:
            page.get_by_text("Cannot connect to the model provider",exact=False).first.wait_for()
            assert len(calls[case]) == 1
            assert "JSON-RPC error" not in page.locator("body").inner_text()
        items = rpc("threads.open",threadId=thread)["items"]
        tools = [i for i in items if i["type"]=="tool_call"]
        assert len(tools)==1 and tools[0]["status"]=="completed"
        assert file.stat().st_mtime_ns==stamp
        print("PASS",case,"one completed write",flush=True)


def run(client, acp, browser):
    for name in steps:
        calls[name] = []
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
        server = listen(stack,0)
        home = Path(tmp).resolve()
        project = home/"项目 folder"
        project.mkdir()
        root = home/".aster/client"
        root.mkdir(parents=True)
        (root/"state.json").write_text(json.dumps({"prefs":{"local":{"language":"en"}}}),encoding="utf-8")
        acl = f'''default_model = "mock/fixture"
import_accounts = []
project_doc_max_bytes = 0
memory {{ llm_extraction = false }}
providers "mock" {{
 protocol = "openai"
 base_url = "http://127.0.0.1:{server.server_port}/v1"
 api_key = "local-test"
 models "fixture" {{}}
}}
'''
        for path in [home/".aster/config.acl",root/"towork.acl"]:
            path.write_text(acl,encoding="utf-8")
        env = dict(PATH=str(acp.parent)+":/usr/bin:/bin",HOME=tmp,TMPDIR=tmp,ASTER_HOME=str(root),
                   TOWORK_HOME=str(root),ASTER_STATE_HOME=str(home/".state"),ASTER_LOG_DIR=str(home/"logs"))
        with subprocess.Popen([client,"serve","--port","0"],env=env,cwd=project,stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL,text=True) as proc:
            page = browser.new_page(locale="en-US",viewport={"width":1420,"height":930})
            try:
                link = proc.stdout.readline().strip()
                url = urlsplit(link)
                assert url.hostname in ("localhost","127.0.0.1")
                page.set_default_timeout(18000)
                page.goto(link)
                exercise(page,"http://"+url.netloc,project,server,stack)
            except Exception:
                print(page.locator("body").inner_text()[-620:],flush=True)
                raise
            finally:
                page.close()
                proc.send_signal(signal.SIGINT)
                try:
                    proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    proc.kill()


with sync_playwright() as play:
    browser = play.chromium.launch(headless=True)
    for name in (sys.argv[1:] or ["desktop","work"]):
        assert name in ("desktop","work")
        print(name,flush=True)
        run(Path("apps",name,"target/debug/aster-client").resolve(strict=True),
            Path("target/debug/aster-acp").resolve(strict=True),browser)
    browser.close()
