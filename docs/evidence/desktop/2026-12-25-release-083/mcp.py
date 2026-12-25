"""Run headless against the built desktop service and real ACP, using a local model fixture."""
import json, os, sys, tempfile, signal, subprocess, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from playwright.sync_api import sync_playwright, expect

calls=[]
class Relay(BaseHTTPRequestHandler):
    def log_message(self,*args): pass
    def do_POST(self):
        body=json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        print('relay',body.get("model"), [t["function"]["name"] for t in body.get("tools",[]) if t["function"]["name"].startswith("mcp__")],flush=True)
        self.send_response(200)
        self.send_header('Content-Type','text/event-stream')
        self.end_headers()
        last = body["messages"][-1]
        calls.append(last)
        finish = "stop"
        if last["role"] == "tool":
            assert "fixture" in str(last["content"]), last
            answer = {"role":"assistant","content":"已完成检索"}
        elif "mcp__books__lookup" in str(last["content"]):
            assert any(t["function"]["name"]=="mcp__books__lookup" for t in body["tools"])
            finish = "tool_calls"
            answer = {"role":"assistant","tool_calls":[{"index":0,"id":"call_fixture","type":"function",
                      "function":{"name":"mcp__books__lookup","arguments":"{}"}}]}
        else:
            answer = {"role":"assistant","content":"已收到请求"}
        for delta in [answer,{}]:
            event={"id":"fixture","object":"chat.completion.chunk","created":1,"model":body["model"],"choices":[{"index":0,"delta":delta,"finish_reason":None if delta else finish}]}
            self.wfile.write(("data: "+json.dumps(event)+"\n\n").encode())
        self.wfile.write(b"data: [DONE]\n\n")

with sync_playwright() as pw, tempfile.TemporaryDirectory() as d:
    root=Path(d).resolve()
    relay=ThreadingHTTPServer(("127.0.0.1",0),Relay)
    threading.Thread(target=relay.serve_forever,daemon=True).start()
    subprocess.run(["rustc","--edition=2021","crates/code/core/tests/fixtures/mcp_fake_server.rs","-o",root/"books"],check=True)
    app=sys.argv[1]
    skill=root/".claude/skills/fixture-skill/SKILL.md"
    skill.parent.mkdir(parents=True)
    skill.write_text("---\nname: fixture-skill\ndescription: Local test\n---\nFixture", encoding="utf-8")
    for binary in [Path(sys.argv[2]),Path(f"apps/{app}/target/debug/aster-client")]:
        os.link(binary,root/binary.name)
    for brand in ["aster", "towork"]:
        folder=root/('.'+brand)
        folder.mkdir()
        (folder/'config.acl').write_text(f'''
default_model = "mock/demo"
project_doc_max_bytes = 0
memory {{ llm_extraction = false }}
providers "mock" {{
  protocol = "openai"
  base_url = "http://127.0.0.1:{relay.server_port}/v1"
  api_key = "local-only-fixture"
  models "demo" {{}}
}}
mcp_servers "books" {{
  transport = "stdio"
  command = "{root}/books"
  enabled = true
  env = {{ ASTER_TEST_MCP_LOG = "{root}/server.log" }}
}}
mcp_servers "disabled" {{
  transport = "stdio"
  command = "not-an-executable"
  enabled = false
}}
''', encoding='utf-8')
    env=dict(HOME=str(root),PATH=f"{root}:/usr/bin:/bin",TMPDIR=d,ASTER_STATE_HOME=d+"/state")
    proc=subprocess.Popen([root/"aster-client","serve","--port","0"],cwd=root,env=env,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,text=True)
    try:
        page=pw.chromium.launch().new_page(locale="en-US")
        page.set_default_timeout(20000)
        link=proc.stdout.readline().strip()
        page.goto(link)
        box=page.locator("textarea:visible").last
        box.wait_for()
        page.get_by_text("mock · demo",exact=True).first.wait_for(timeout=20000)
        box.fill("/fixture-ski")
        page.get_by_role("option",name="/fixture-skill").click()
        expect(box).to_have_value(f"@{skill} ")
        box.fill("/mcp")
        connector=page.get_by_role("option", name="/mcp:books")
        expect(connector).to_have_count(1)
        expect(page.get_by_role("option", name="/mcp:disabled")).to_have_count(0)
        expect(page.get_by_role("option").get_by_text("/mcp",exact=True)).to_have_count(1)
        expect(page.get_by_text("won’t run here",exact=False)).to_have_count(0)
        if sys.argv[3] == "dispatch":
            page.get_by_role("option").get_by_text("/mcp",exact=True).click()
            expect(box).to_have_value("/mcp ")
            box.press("Enter")
            page.get_by_text("MCP: 1 server(s), 1 tool(s)",exact=False).first.wait_for(timeout=30000)
            assert not calls
            box.fill("/mcp")
            expect(page.get_by_role("option").get_by_text("/mcp",exact=True)).to_have_count(1)
            expect(page.get_by_text("won’t run here",exact=False)).to_have_count(0)
            print(app,"PASS local /mcp executed with zero model requests")
            sys.exit(0)
        box.fill("/mcp:books")
        expect(connector).to_be_visible()
        expect(page.get_by_text("won’t run here",exact=False)).to_have_count(0)
        box.press("Enter")
        expect(box).to_have_value("Use the books MCP connector to ")
        assert not calls
        assert not (root/"server.log").exists()
        box.press_sequentially("start")
        box.press("Enter")
        page.get_by_text("已收到请求",exact=True).first.wait_for(timeout=45000)
        box.fill("/mcp")
        expect(page.get_by_role("option").get_by_text("/mcp",exact=True)).to_have_count(1)
        expect(page.get_by_text("won’t run here",exact=False)).to_have_count(0)
        box.fill("/lookup")
        page.get_by_role("option",name="/mcp:books:lookup").click()
        expect(box).to_have_value("Use the mcp__books__lookup MCP tool to ")
        assert len(calls)==1
        box.press_sequentially("look up")
        box.press("Enter")
        page.get_by_role("button",name="Yes, proceed").first.click(timeout=15000)
        page.get_by_text("已完成检索",exact=True).first.wait_for(timeout=30000)
        assert [m["role"] for m in calls]==["user","user","tool"]
        assert (root/"server.log").is_file()
        print(app,"PASS")
    finally:
        proc.send_signal(signal.SIGINT)
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
            raise
        relay.shutdown()
        relay.server_close()
