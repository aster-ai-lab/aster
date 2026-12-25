"""Check the scheduled-task draft contract with native K ACP and a loopback model."""
import argparse
import contextlib
import json
import os
import queue
import select
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit, urlunsplit, urlencode

ROOT = Path.cwd()
sys.path.insert(0, str(ROOT / "scripts/kact"))
from replay import test_environment, read_output
from toolchain import sha

PROMPT = "Remind me to drink water at minute 10 of each hour."
TOOL = "draft_scheduled_task"
TITLE = "Water break"
DRAFT = dict(title=TITLE, prompt="Drink water.", repeat="cron", expression="10 * * * *")
FINAL = "Review and save the draft to start receiving reminders."


class Provider(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "-1"))
        if self.path != "/v1/chat/completions" or not 0 < n < (1 << 22):
            return self.send_error(400)
        req = json.loads(self.rfile.read(n))
        streaming = req.get("stream") is True
        if streaming:
            tools = [t.get("function", {}).get("name") for t in req.get("tools", [])]
            self.server.calls.append((tools, req["messages"]))
            if not self.server.task:
                delta = dict(content="No schedule capability.")
            elif any(m["role"] == "tool" for m in req["messages"]):
                delta = dict(content=FINAL)
            else:
                fn = dict(name=TOOL, arguments=json.dumps(DRAFT))
                delta = dict(tool_calls=[dict(index=0, id="call-draft-419", type="function", function=fn)])
            finish = "tool_calls" if "tool_calls" in delta else "stop"
            parts = [dict(delta=delta), dict(delta={}, finish_reason=finish)]
            events = "".join("data: " + json.dumps(dict(choices=[p])) + "\n\n" for p in parts)
            body = (events + "data: [DONE]\n\n").encode()
        else:
            message = dict(role="assistant", content="[]")
            choice = dict(index=0, finish_reason="stop", message=message)
            usage = dict(prompt_tokens=1, completion_tokens=1, total_tokens=2)
            body = json.dumps(dict(id="aux", object="chat.completion", choices=[choice], usage=usage)).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream" if streaming else "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def receipt(server):
    assert len(server.calls) == 2
    assert all(TOOL in tools for tools, _ in server.calls)
    assert any(m["role"] == "user" and PROMPT in str(m.get("content")) for m in server.calls[0][1])
    results = [m for m in server.calls[1][1] if m["role"] == "tool"]
    assert len(results) == 1 and "Nothing is scheduled" in str(results[0]["content"])


def exchange(proc, workspace, feature, provider):
    frames = queue.Queue()
    threading.Thread(target=read_output, args=(proc.stdout, frames), daemon=True).start()
    events = []

    def call(i, method, params):
        request = dict(jsonrpc="2.0", id=i, method=method, params=params)
        proc.stdin.write(json.dumps(request).encode() + b"\n")
        proc.stdin.flush()
        for _ in range(512):
            frame = json.loads(frames.get(timeout=30))
            assert frame.get("jsonrpc") == "2.0"
            if frame.get("id") == i:
                return frame
            if frame.get("method") == "session/update":
                events.append(frame["params"]["update"])
        raise RuntimeError("Too many events")

    assert "result" in call(1, "initialize", dict(protocolVersion=1, clientCapabilities={}))
    params = dict(cwd=str(workspace), mcpServers=[])
    if feature is not None:
        params["_meta"] = dict(asterHost=dict(scheduledTaskDraft=feature))
    opened = call(2, "session/new", params)
    if feature == "malformed":
        assert opened["error"]["code"] == -32602 and not provider.calls
        return
    sid = opened["result"]["sessionId"]
    turn = call(3, "session/prompt", dict(sessionId=sid, prompt=[dict(type="text", text=PROMPT)]))
    assert turn["result"]["stopReason"] == "end_turn"
    if feature is not True:
        assert len(provider.calls) == 1 and TOOL not in provider.calls[0][0]
        return
    receipt(provider)
    initial = [m for m in events if m.get("sessionUpdate") == "tool_call"]
    assert len(initial) == 1 and initial[0]["rawInput"] == dict(DRAFT, variant="ScheduledTaskDraft")
    call_id = initial[0]["toolCallId"]
    assert call_id and initial[0]["status"] == "pending"
    completed = [e for e in events if e.get("status") == "completed"]
    assert len(completed) == 1 and completed[0]["toolCallId"] == call_id


def acp(agent, root, env, provider):
    for feature in [None, False, "malformed", True]:
        provider.task = feature is True
        provider.calls.clear()
        workspace = root / ("cw " + str(feature))
        workspace.mkdir()
        command = [agent, "--cwd", workspace, "--desktop-catalog", "--configured-models-only"]
        with subprocess.Popen(command, cwd=workspace, env=env, stdin=-1, stdout=-1) as proc:
            try:
                exchange(proc, workspace, feature, provider)
            finally:
                proc.stdin.close()
                try:
                    assert proc.wait(timeout=20) == 0
                except subprocess.TimeoutExpired:
                    proc.kill()
                    raise
        print("ACP", feature, "OK", flush=True)


@contextlib.contextmanager
def browser_host(host, project, env, browser, path, errors):
    from live_cli import stop_client
    proc = subprocess.Popen([host, "serve", "--port", "0"], cwd=project, env=env,
                            stdout=-1, stdin=subprocess.DEVNULL, start_new_session=True)
    page = None
    try:
        assert select.select([proc.stdout], [], [], 40)[0], "Host did not report an origin"
        endpoint = urlsplit(proc.stdout.readline(8192).decode().strip())
        assert endpoint.scheme == "http" and endpoint.hostname == "127.0.0.1"
        assert endpoint.port and endpoint.fragment and not endpoint.username
        page = browser.new_page(viewport={"width": 1440, "height": 940}, locale="en-US",
                                service_workers="block")
        page.route("**/*", lambda r: r.continue_() if urlsplit(r.request.url).netloc == endpoint.netloc else r.abort())
        page.on("pageerror", lambda _: errors.append("pageerror"))
        page.set_default_timeout(45000)
        query = {"lang": "en"}
        if path == "/new":
            query.update(agent="aster", project=str(project))
        page.goto(urlunsplit(endpoint._replace(path=path, query=urlencode(query))), wait_until="domcontentloaded")
        yield page, proc
    except Exception:
        if page is not None:
            print("Brief page state:", page.locator("body").inner_text(timeout=5000)[-500:].replace(str(project),"<test>"))
        raise
    finally:
        if page is not None:
            page.close()
        stop_client(proc)
        proc.stdout.close()

def desktop(args, agent, root, env, provider):
    from live_cli import verify_child
    from playwright.sync_api import sync_playwright, expect
    host = args.host.resolve(strict=True)
    web = args.web.resolve(strict=True)
    print("Host and renderer", args.kind, sha(host), sha(web / "index.html"), flush=True)
    profile = root / "profile"
    project = root / "Docs Δ"
    project.mkdir()
    profile.mkdir()
    env.update(ASTER_HOME=str(profile), TOWORK_HOME=str(profile), ASTER_WEB_DIR=str(web))
    shutil.copyfile(env["ASTER_CONFIG"], root / "config.acl")
    shutil.copyfile(env["ASTER_CONFIG"], profile / "towork.acl")
    def tasks():
        return json.loads((profile / "state.json").read_bytes()).get("scheduledTasks", {})
    def button(scope, name):
        return scope.get_by_role("button", name=name, exact=True)
    def enabled(page):
        return page.get_by_role("switch", name="Enabled", exact=True)
    errors = []
    expect.set_options(timeout=30000)
    cache = ROOT / "target/k-dev/pw-browsers"
    if cache.is_dir():
        os.environ.setdefault("PLAYWRIGHT_BROWSERS_PATH", str(cache))
    with sync_playwright() as pw:
        browser = pw.chromium.launch(headless=True, args=["--disable-background-networking", "--disable-sync",
                                                        "--disable-component-update", "--no-first-run"])
        try:
            with browser_host(host, project, env, browser, "/new", errors) as (page, proc):
                page.get_by_text("gpt", exact=False).first.wait_for()
                composer = page.locator("textarea[data-composer]").first
                composer.fill(PROMPT)
                button(page, "Send").click()
                review = button(page, "Review scheduled task")
                expect(review).to_be_visible()
                expect(page.get_by_text(FINAL, exact=False).first).to_be_visible()
                assert verify_child(proc.pid, agent)
                receipt(provider)
                assert not tasks()
                review.click()
                dialog = page.get_by_role("dialog")
                expect(dialog.get_by_label("Cron expression", exact=True)).to_have_value(DRAFT["expression"])
                expect(dialog.get_by_label("Name", exact=True)).to_have_value(TITLE)
                expect(dialog.get_by_label("Instructions", exact=True)).to_have_value(DRAFT["prompt"])
                button(dialog, "Cancel").click()
                expect(dialog).not_to_be_visible()
                assert not tasks()
                print("Draft and cancellation OK", flush=True)
                review.click()
                before = time.monotonic()
                button(dialog, "Save").click()
                expect(page.get_by_role("heading", name=TITLE, exact=True)).to_be_visible()
                elapsed = time.monotonic() - before
                print("Save to detail", round(elapsed*1000), "ms", flush=True)
                assert elapsed < 3, "The task did not become visible within 3 s"
                expect(page.get_by_text("Created from chat",exact=True)).to_be_visible()
                expect(page.get_by_text("Next run", exact=False).first).to_be_visible()
                assert len(tasks()) == 1
                task_id, task = next(iter(tasks().items()))
                assert task["draftSource"][0].startswith("aster:") and task["draftSource"][1]
                assert task["expression"] == DRAFT["expression"] and task["title"] == TITLE
                assert task["prompt"] == DRAFT["prompt"] and task["executionMode"] == "yolo"
                assert task["nextRun"] > time.time()*1000 and time.localtime(task["nextRun"]/1000).tm_min == 10
                assert not task["paused"] and task["cwd"] == str(project)
                enabled(page).click()
                expect(enabled(page)).not_to_be_checked()
                assert tasks()[task_id]["paused"]
                print("Creation and pause OK", flush=True)
            with browser_host(host, project, env, browser, "/tasks", errors) as (page, _):
                button(page, TITLE).click()
                expect(enabled(page)).not_to_be_checked()
                expect(page.get_by_text("Created from chat",exact=True)).to_be_visible()
                assert list(tasks()) == [task_id]
                button(page, "Edit").click()
                dialog = page.get_by_role("dialog")
                dialog.get_by_label("Name", exact=True).fill("Revised water break")
                dialog.get_by_label("Cron expression", exact=True).fill("20 * * * *")
                button(dialog, "Save").click()
                expect(page.get_by_role("heading", name="Revised water break", exact=True)).to_be_visible()
                edited = tasks()[task_id]
                assert edited["draftSource"] == task["draftSource"] and edited["paused"]
                assert edited["expression"] == "20 * * * *"
                enabled(page).click()
                expect(enabled(page)).to_be_checked()
                assert not tasks()[task_id]["paused"]
                button(page, "Delete").click()
                button(page.get_by_role("dialog"), "Delete").click()
                expect(page.get_by_role("dialog")).not_to_be_visible()
                expect(page.get_by_role("heading", name="Revised water break", exact=True)).not_to_be_visible()
                assert not tasks()
                assert not errors
                print("Host restart, list, edit, resume and delete OK", flush=True)
        finally:
            browser.close()


def main():
    if not __debug__:
        raise SystemExit("This test requires Python assertions")
    parser = argparse.ArgumentParser()
    parser.add_argument("kind", choices=["protocol", "desktop", "work"])
    parser.add_argument("--agent", type=Path, required=True)
    parser.add_argument("--host", type=Path)
    parser.add_argument("--web", type=Path)
    args = parser.parse_args()
    if args.kind != "protocol" and not (args.host and args.web):
        parser.error("Browser mode requires --host and --web")
    agent = args.agent.resolve(strict=True)
    print("ACP SHA", sha(agent), flush=True)
    with tempfile.TemporaryDirectory(prefix="desktop-419-") as tmp:
        with ThreadingHTTPServer(("127.0.0.1", 0), Provider) as server:
            server.calls = []
            server.task = True
            threading.Thread(target=server.serve_forever, daemon=True).start()
            root = Path(tmp).resolve()
            env = test_environment(root, server.server_port)
            system = [str(Path(env["SystemRoot"]) / "System32")] if os.name == "nt" else ["/usr/bin", "/bin"]
            env.update(PATH=os.pathsep.join([str(agent.parent), *system]), LANG="en_US.UTF-8")
            try:
                if args.kind == "protocol":
                    acp(agent, root, env, server)
                else:
                    desktop(args, agent, root, env, server)
            finally:
                server.shutdown()


if __name__ == "__main__":
    main()
