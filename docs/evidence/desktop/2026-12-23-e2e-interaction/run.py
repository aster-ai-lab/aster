"""Exercise Aster Desktop interaction cards against a loopback model."""
import json
import os
import signal
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import quote, urlsplit

from playwright.sync_api import sync_playwright, expect

STEPS = {
    "ask399": [("ask_user", {"question":"What is the release code?", "options":[], "allow_free_text":True})],
    "choice399": [("ask_user", {"question":"Choose a route", "options":["East route","West route"],"allow_free_text":False})],
    "write394": [("write", {"file_path":"must-not-exist.txt","content":"must not run"})],
    "stats397": [
        ("read", {"file_path":"sample.txt","limit":1}),
        ("read", {"file_path":"sample.txt","offset":1,"limit":2}),
        ("search", {"mode":"grep","query":"needle","path":"sample.txt"}),
        ("read", {"file_path":"missing.txt"}),
    ],
}
calls = {name: [] for name in STEPS}


class Relay(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        # Pre-analysis runs independently of the streamed tool sequence.
        if not request.get("stream"):
            delta, stop = {"role":"assistant","content":"{}"}, "stop"
            body = json.dumps({"id":"fixture","model":request["model"],"object":"chat.completion","created":1,
                "choices":[{"index":0,"message":delta,"finish_reason":stop}]}).encode()
            self.send_response(200)
            self.send_header("Content-Type","application/json")
            self.send_header("Content-Length",str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        history = json.dumps(request.get("messages", []), ensure_ascii=False)
        case = next((name for name in STEPS if name in history),None)
        if not case:
            print("auxiliary request", bool(request.get("stream")), flush=True)
            self.send_error(400)
            return
        index = len(calls[case])
        calls[case].append(request["messages"][-1]["content"])
        if index < len(STEPS[case]):
            tool, args = STEPS[case][index]
            names = [t["function"]["name"] for t in request.get("tools", [])]
            print(case, index, tool, "advertised", tool in names, flush=True)
            if tool not in names:
                self.send_error(400)
                return
            call = {"index": 0,"id":f"call_{case}_{index}","type":"function",
                    "function":{"name":tool,"arguments":json.dumps(args)}}
            delta, stop = {"role":"assistant","tool_calls":[call]}, "tool_calls"
        else:
            delta, stop = {"role":"assistant","content":f"Done {case} step {index}."}, "stop"
        chunks = []
        for data, reason in [(delta,None), ({},stop)]:
            chunk = {"id":"interaction","object":"chat.completion.chunk","created":1,
                     "model":request["model"],"choices":[{"index":0,"delta":data,"finish_reason":reason}]}
            chunks.append("data: "+json.dumps(chunk)+"\n\n")
        body = ("".join(chunks)+"data: [DONE]\n\n").encode()
        self.send_response(200)
        self.send_header("Content-Type","text/event-stream")
        self.send_header("Content-Length",str(len(body)))
        self.end_headers()
        self.wfile.write(body)


RPC = """([method,params]) => new Promise((resolve,reject) => {
  const ws = new WebSocket('ws://'+location.host+'/api/ws');
  const timer = setTimeout(()=>{ ws.close(); reject(new Error(method+' timed out')) },40000);
  ws.onopen = () => ws.send(JSON.stringify({id:1,method:'app.hello',
    params:{clientName:'interaction',protocolVersion:1,session:sessionStorage.getItem('aster:session')}}));
  ws.onmessage = ({data}) => {
    const r = JSON.parse(data);
    if (!r.id) return;
    if(r.error){clearTimeout(timer);ws.close();reject(new Error(method+' '+r.error.code+' '+r.error.message));return}
    if(r.id===1) ws.send(JSON.stringify({id:2,method,params}));
    else {clearTimeout(timer);ws.close();resolve(r.result)}
  };
})"""


def exercise(page, origin, cwd):
    def rpc(method, **params):
        return page.evaluate(RPC, [method,params])

    def start(case):
        t = rpc("threads.start",agentId="aster",cwd=str(cwd),
                content=[{"type":"text","text":case}],options={})["thread"]["id"]
        page.goto(origin+"/t/"+quote(t,safe=""))
        return t

    page.wait_for_function("!!sessionStorage.getItem('aster:session')")
    assert any(a["id"]=="aster" and a["installed"] for a in rpc("agents.list")["agents"])
    print("Connected", flush=True)
    page.goto(origin+"/settings/general")
    page.get_by_text("Confirmation wait timeout",exact=True).first.wait_for()
    page.get_by_role("button",name="30 minutes (Default)").click()
    page.get_by_text("Never expire",exact=True).last.click()
    expect(page.get_by_role("button",name="Never expire")).to_be_visible()
    assert rpc("settings.get")["confirmationTimeoutSecs"] == 0
    print("Never expire set",flush=True)
    failed = []
    for case in STEPS:
        try:
            if case == "write394":
                assert rpc("settings.update",patch={"confirmationTimeoutSecs":10})["confirmationTimeoutSecs"] == 10
            t = start(case)
            if case == "ask399":
                field = page.locator("fieldset input")
                field.wait_for()
                assert not page.get_by_text("Answer in text",exact=True).count()
                expect(field).to_be_focused()
                expect(page.locator('[data-confirmation-countdown="never"]')).to_be_visible()
                field.fill("Orchid-761 自由回答")
                page.locator('form:has(fieldset) button[type="submit"]').click()
                page.get_by_text("Done ask399 step 1.",exact=False).first.wait_for()
                assert json.loads(calls[case][1])["answer"] == "Orchid-761 自由回答"
            elif case == "choice399":
                page.get_by_role("button",name="West route").click()
                page.locator('form:has(fieldset) button[type="submit"]').click()
                page.get_by_text("Done choice399 step 1.",exact=False).first.wait_for()
                assert json.loads(calls[case][1])["answer"] == "West route"
            elif case == "write394":
                badge=page.locator("[data-confirmation-countdown]").first
                badge.wait_for()
                secs=int(badge.get_attribute("data-confirmation-countdown"))
                page.wait_for_timeout(1300)
                assert 0<int(badge.get_attribute("data-confirmation-countdown"))<secs<=10
                banner=page.locator('[data-request-timed-out="true"]')
                badge.wait_for(state="hidden", timeout=16000)
                page.locator('[data-work-group="done"]').first.wait_for()
                data = rpc("threads.open", threadId=t)
                request, = [item for item in data["items"] if item["type"] == "request"]
                assert request["timedOut"]["timeoutSecs"] == 10
                assert request["timedOut"]["reason"] == "permission_timeout"
                assert request["resolution"]["type"] == "cancelled"
                print("countdown started at", secs, "seconds, then permission_timeout")
                print("banner initially visible",banner.is_visible(),flush=True)
                if not banner.is_visible():
                    page.locator('[data-work-group="done"]').get_by_text("Worked",exact=False).first.click()
                banner.wait_for(timeout=2500)
                assert not (cwd/"must-not-exist.txt").exists()
                banner.get_by_role("button",name="Continue").click()
                page.get_by_text("Done write394",exact=False).last.wait_for()
                assert calls[case][-1].startswith("I am back. Please continue")
                assert not (cwd/"must-not-exist.txt").exists()
            else:
                page.get_by_text("Done stats397 step 4.",exact=False).first.wait_for()
                summary = "Worked · 4 steps · 1 failed · Read 1 file · 1 search"
                page.get_by_text(summary, exact=True).first.wait_for()
                data = rpc("threads.open", threadId=t)
                tools = [(i["kind"], i["status"]) for i in data["items"] if i["type"] == "tool_call"]
                assert tools == [
                    ("read", "completed"), ("read", "completed"),
                    ("search", "completed"), ("read", "failed"),
                ], tools
                assert "2 match(es) in 1 file(s)" in calls[case][3]
                print(summary)
            print("PASS",case,flush=True)
        except Exception as exc:
            print("FAIL",case,str(exc)[:330],flush=True)
            failed.append(case)
    assert not failed,failed


def main():
    client, acp = [Path(s).resolve(strict=True) for s in sys.argv[1:]]
    assert acp.name == "aster-acp" and os.access(acp, os.X_OK)
    with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(("127.0.0.1",0), Relay) as server:
        home=Path(tmp).resolve()
        cwd=home/"project 交互"
        cwd.mkdir()
        (cwd/"sample.txt").write_text("one needle\ntwo needle\nthree\n",encoding="utf-8")
        (home/".aster/client").mkdir(parents=True)
        (home/".aster/client/state.json").write_text(json.dumps({"prefs":{"local":{"language":"en"}}}),encoding="utf-8")
        (home/".aster/config.acl").write_text(f'''default_model = "mock/fixture"
import_accounts = []
project_doc_max_bytes = 0
memory {{ llm_extraction = false }}
providers "mock" {{
 protocol = "openai"
 base_url = "http://127.0.0.1:{server.server_port}/v1"
 api_key = "local-only-fixture"
 models "fixture" {{}}
}}
''',encoding="utf-8")
        threading.Thread(target=server.serve_forever,daemon=True).start()
        env={"PATH":str(acp.parent)+":/usr/bin:/bin","HOME":str(home),"TMPDIR":str(home),
             "ASTER_HOME":str(home/".aster/client"),"ASTER_STATE_HOME":str(home/".state"),
             "ASTER_LOG_DIR":str(home/"logs")}
        proc=subprocess.Popen([client,"serve","--port","0"],env=env,cwd=cwd,stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL,text=True)
        try:
            link=proc.stdout.readline().strip()
            url=urlsplit(link)
            assert url.hostname in ("localhost","127.0.0.1")
            with sync_playwright() as play:
                browser=play.chromium.launch(headless=True)
                print("Chromium", browser.version)
                page=browser.new_page(locale="en-US",viewport={"width":1420,"height":930})
                page.route("**/*",lambda route: route.continue_() if urlsplit(route.request.url).hostname in ("localhost","127.0.0.1") else route.abort())
                page.set_default_timeout(12000)
                page.goto(link)
                try:
                    exercise(page, "http://"+url.netloc,cwd)
                except Exception:
                    print("last UI",page.locator("body").inner_text()[-860:],flush=True)
                    raise
                finally:
                    browser.close()
        finally:
            proc.send_signal(signal.SIGINT)
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
            server.shutdown()


if __name__ == "__main__":
    main()
