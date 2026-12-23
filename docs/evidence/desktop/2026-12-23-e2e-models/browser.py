"""Drive the production renderer, real Desktop service and ACP against a local relay."""

import argparse
import json
import os
import signal
import sqlite3
import subprocess
import tempfile
import threading
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import quote, urlencode, urlsplit

from playwright.sync_api import expect, sync_playwright

CLIENT: Path
ACP = Path("target/debug/aster-acp").resolve(strict=True)
expect.set_options(timeout=20000)


class Relay(BaseHTTPRequestHandler):
    def do_POST(self):
        data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        stream = data.get("stream", False)
        if stream:
            self.server.calls.append((data["model"], json.dumps(data["messages"])))
            print("relay", len(self.server.calls), data["model"], len(data["messages"]), flush=True)
            if "hold-current" in json.dumps(data["messages"][-1]):
                self.server.busy.set()
                assert self.server.release.wait(45)
        if data["model"] == "previous" and getattr(self.server, "reject", None):
            temporary = getattr(self.server, "temporary", False)
            code = "rate_limit_exceeded" if temporary else (
                "insufficient_quota" if self.server.reject in (402, 429) else "request_failed"
            )
            body = json.dumps({"error": {"code": code, "message": "private-fixture"}}).encode()
            self.send_response(self.server.reject)
            if temporary:
                self.server.reject = None
            self.send_header("Retry-After", "0.05")
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        answer = {"role": "assistant", "content": "answer-" + str(len(self.server.calls))}
        if stream:
            chunks = []
            for delta, finish in [(answer, None), ({}, "stop")]:
                obj = {
                    "id": "fixture", "object": "chat.completion.chunk", "created": 1, "model": data["model"],
                    "choices": [{"index": 0, "delta": delta, "finish_reason": finish}],
                }
                chunks.append(f"data: {json.dumps(obj)}\n\n")
            body = ("".join(chunks) + "data: [DONE]\n\n").encode()
        else:
            body = json.dumps({"choices": [{"message": answer, "finish_reason": "stop"}]}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream" if stream else "application/json")
        self.send_header("Content-Length", str(len(body)))
        try:
            self.end_headers()
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            print("relay disconnected", flush=True)
            self.server.disconnected.set()


def configure(home, port, added=False):
    (home / ACL).write_text(f'''
default_model = "mock/previous"
import_accounts = ["cursor"]
project_doc_max_bytes = 0
memory {{ llm_extraction = false }}
providers "mock" {{
 protocol = "openai"
 base_url = "http://127.0.0.1:{port}/v1"
 api_key = "local-only-fixture"
 models "previous" {{}}
 {'models "flash" {}' if added else ''}
}}
providers "missing" {{
 protocol = "openai"
 base_url = "http://127.0.0.1:{port}/v1"
 api_key = env("NEVER_SET_TEST_KEY")
 models "no-key" {{}}
}}
''', encoding="utf-8")


def setup(home):
    work = home / "project 甲"
    work.mkdir()
    (home / CLIENT_HOME).mkdir(parents=True)
    fixture = home / "fixture"
    fixture.mkdir()
    auth = {"email": "test@example.com", "authId": "fixture", "userId": "fixture"}
    (fixture / "cli-config.json").write_text(json.dumps({"authInfo": auth}), encoding="utf-8")
    (fixture / "token").write_text("synthetic-only", encoding="utf-8")
    (fixture / "models").write_text("Available models\n\nauto - Auto (current, default)\n", encoding="utf-8")
    return work


@contextmanager
def desktop(browser, home, work, path, notice=None):
    fixture = home / "fixture"
    env = {
        "PATH": f"{ACP.parent}:/usr/bin:/bin", "HOME": str(home), "TMPDIR": str(home),
        HOME_KEY: str(home / CLIENT_HOME), "ASTER_CONFIG": str(home / ACL), "ASTER_STATE_HOME": str(home / ".state"),
        "ASTER_LOG_DIR": str(home / "logs"), "ASTER_CURSOR_HOME": str(fixture),
        "ASTER_CURSOR_TOKEN_FILE": str(fixture / "token"), "ASTER_CURSOR_MODELS_FILE": str(fixture / "models"),
    }
    with subprocess.Popen([CLIENT, "serve", "--port", "0"], cwd=work, env=env, stdout=subprocess.PIPE,
                          start_new_session=True, encoding="utf-8") as proc:
        context = browser.new_context(viewport={"width": 1440, "height": 1000})
        context.set_default_timeout(20000)
        try:
            link = urlsplit(proc.stdout.readline().strip())
            assert link.hostname in {"127.0.0.1", "localhost"}
            origin = f"{link.scheme}://{link.netloc}"
            page = context.new_page()
            if notice is not None:
                # Simulate a legacy notice at the renderer boundary only.
                def inject(ws):
                    server = ws.connect_to_server()
                    original = "Payment required (HTTP 402). Check your balance or switch models."
                    server.on_message(lambda frame: ws.send(
                        frame.replace(original, notice) if isinstance(frame, str) else frame
                    ))
                page.route_web_socket("**/api/ws", inject)
            page.goto(origin + path + "#" + link.fragment)
            yield page, origin
        except Exception:
            for tab in context.pages:
                print("Current page", urlsplit(tab.url).path, tab.locator("body").inner_text()[-800:])
            raise
        finally:
            context.close()
            if proc.poll() is None:
                proc.send_signal(signal.SIGINT)
                try:
                    proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    os.killpg(proc.pid, signal.SIGKILL)


def snapshot(home, thread):
    uri = (home / CLIENT_HOME / "index.db").as_uri() + "?mode=ro"
    with sqlite3.connect(uri, uri=True) as db:
        data, = db.execute("SELECT options FROM thread_options WHERE thread=?", (thread,)).fetchone()
    model = next(option for option in json.loads(data) if option["category"] == "model")
    return model["currentValue"], {choice["value"] for choice in model["choices"]}


def button(page, name):
    return page.get_by_role("button", name=name, exact=True)


def composer(page):
    return page.locator("textarea[data-composer]:visible")


def prompt(page, relay, message, turns):
    index = len(relay.calls)
    displayed = button(page, "Model").get_attribute("title").splitlines()[1]
    print("displayed model", displayed, flush=True)
    composer(page).fill(message)
    button(page, "Send").click()
    expect(button(page, "Fork from here")).to_have_count(turns)
    assert len(relay.calls) == index + 1
    model, body = relay.calls[-1]
    assert displayed == f"mock/{model}" and message in body
    return composer(page).get_attribute("data-composer"), model, body


def catalog(page, added, imported):
    button(page, "Model").click()
    option = lambda value: page.locator(f'button[role="option"][title="{value}"]')
    expect(page.locator("body")).not_to_contain_text("From Aster ACL provider")
    expect(option("mock/previous")).to_contain_text("Credentials from configuration · 127.0.0.1")
    expect(option("mock/flash")).to_have_count(int(added))
    expect(option("missing/no-key")).to_have_count(0)
    cursor = page.locator('button[role="option"][title^="cursor/"]')
    if imported:
        expect(cursor.first).to_contain_text("Imported Cursor account · api2.cursor.sh")
    else:
        expect(cursor).to_have_count(0)
    expect(page.get_by_text("Last loaded model details.", exact=False)).to_be_visible()


def dismiss(page):
    page.keyboard.press("Escape")
    expect(page.get_by_role("listbox", name="Model")).to_have_count(0)


def rename(page, title):
    page.locator("h1").dblclick()
    field = page.get_by_role("textbox", name="Rename thread")
    field.fill(title)
    field.press("Enter")
    expect(page.locator("h1")).to_have_text(title)


def reconnect(page):
    # Close the actual browser socket without replacing the transport or its handlers.
    cdp = page.context.new_cdp_session(page)
    prototype = cdp.send("Runtime.evaluate", {"expression": "WebSocket.prototype"})["result"]
    sockets = cdp.send("Runtime.queryObjects", {"prototypeObjectId": prototype["objectId"]})["objects"]
    with page.expect_websocket(lambda ws: ws.url.endswith("/api/ws")):
        result = cdp.send("Runtime.callFunctionOn", {
            "objectId": sockets["objectId"],
            "functionDeclaration": """function() {
              const active = this.filter(ws => ws.readyState === 1 && ws.url.endsWith('/api/ws'));
              if (active.length === 1) active[0].close();
              return active.length;
            }""",
            "returnByValue": True,
        })
        assert result["result"]["value"] == 1
    cdp.detach()


def run(browser, home, relay):
    work = setup(home)
    configure(home, relay.server_port)
    fixture = home / "fixture"
    before = {p.name: p.read_bytes() for p in fixture.iterdir()}
    new = "/new?" + urlencode({"project": str(work), "agent": "aster", "lang": "en"})
    with desktop(browser, home, work, new) as (page, origin):
        catalog(page, False, True)
        dismiss(page)
        source, model, _ = prompt(page, relay, "first-001", 1)
        assert source.startswith("aster:") and model == "previous"
        source_path = "/t/" + quote(source, safe="") + "?lang=en"
        with page.expect_popup() as tab:
            page.evaluate("url => { window.open(url); }", origin + new)
        other = tab.value
        second, model, _ = prompt(other, relay, "separate-002", 1)
        assert second != source and model == "previous"
        for thread in [source, second]:
            assert "mock/flash" not in snapshot(home, thread)[1]
        print("two old sessions ready", flush=True)
        configure(home, relay.server_port, True)
        other.goto(origin + "/settings/models?lang=en")
        refresh = button(other, "Refresh")
        refresh.click()
        expect(refresh).to_be_enabled()
        catalog(page, True, True)
        page.locator('button[role="option"][title="mock/flash"]').click()
        expect(button(page, "Model")).to_have_attribute("aria-description",
            "mock/flash\nCredentials from configuration · 127.0.0.1\nLast loaded model details. Reload models after changing settings.")
        assert len(relay.calls) == 2
        selected, choices = snapshot(home, second)
        assert selected == "mock/previous" and "mock/flash" in choices
        print("catalog refresh without prompting, SQLite and model selection passed", flush=True)
        accounts = button(other, "Subscription accounts")
        if accounts.get_attribute("aria-expanded") != "true":
            accounts.click()
        deny = other.get_by_role("switch", name="Block all account imports")
        deny.click()
        expect(deny).to_be_checked()
        expect(deny).to_be_enabled()
        for name in ["Cursor", "Codex", "Grok"]:
            expect(other.get_by_role("switch", name=name, exact=True)).to_be_disabled()
        catalog(page, True, False)
        dismiss(page)
        actual, model, messages = prompt(page, relay, "later-003", 2)
        assert actual == source and model == "flash" and "first-001" in messages and "separate-002" not in messages
        print("denial, reload, next send and prior context passed", flush=True)
        composer(page).fill("draft through reconnect")
        reconnect(page)
        catalog(page, True, False)
        dismiss(page)
        expect(composer(page)).to_have_value("draft through reconnect")
        composer(page).fill("")
        assert len(relay.calls) == 3
        print("WebSocket reconnected with draft intact", flush=True)
        ids = []
        for title in ["Branch Alpha", "Branch Beta"]:
            button(page, "Fork from here").first.click()
            expect(composer(page)).not_to_have_attribute("data-composer", source)
            expect(page.get_by_text("answer-1", exact=True)).to_be_visible()
            expect(page.get_by_text("answer-3", exact=True)).to_have_count(0)
            inherited = button(page, "Fork from here").count()
            print("inherited native checkpoints", inherited, flush=True)
            child, model, history = prompt(page, relay, title, inherited + 1)
            assert model == "flash"
            assert child != source and child not in ids
            ids.append(child)
            assert "first-001" in history and "later-003" not in history and "separate-002" not in history
            if title == "Branch Beta":
                assert "Branch Alpha" not in history
            rename(page, title)
            page.get_by_title("Open parent session", exact=True).click()
            expect(composer(page)).to_have_attribute("data-composer", source)
            expect(button(page, "Fork from here")).to_have_count(2)
            expect(page.locator(f'[data-item-id] button[title="{title}"]')).to_be_in_viewport()
        print("two independent branches and return to source passed", flush=True)
        page.locator('[data-item-id] button[title="Branch Alpha"]').click()
        expect(composer(page)).to_have_attribute("data-composer", ids[0])
        group = page.get_by_role("button", name="Branches", exact=True)
        group.click()
        expect(group).to_have_attribute("aria-expanded", "false")
        group.click()
        row = page.locator('button[title="Branch Alpha"][aria-current="page"]')
        row.hover()
        row.get_by_role("button", name="Archive", exact=True).click()
        expect(page.get_by_text("Thread archived", exact=True)).to_be_visible()
        page.goto(origin + source_path)
        expect(button(page, "Fork from here")).to_have_count(2)
        print("fold, expand, archive and renderer reload passed", flush=True)
    with desktop(browser, home, work, source_path) as (page, origin):
        expect(button(page, "Fork from here")).to_have_count(2)
        catalog(page, True, False)
        dismiss(page)
        for title in ["Branch Alpha", "Branch Beta"]:
            link = page.locator(f'[data-item-id] button[title="{title}"]')
            expect(link).to_be_visible()
            assert link.locator("span.italic").count() == int(title == "Branch Alpha")
        page.locator('[data-item-id] button[title="Branch Beta"]').click()
        expect(composer(page)).to_have_attribute("data-composer", ids[1])
        expect(page.get_by_text("answer-5", exact=True)).to_be_visible()
        expect(page.get_by_text("answer-3", exact=True)).to_have_count(0)
        expect(page.get_by_text("answer-4", exact=True)).to_have_count(0)
        assert len(relay.calls) == 5
        expect(button(page, "Model")).to_contain_text("flash")
        print("restart, denial and both branch links passed", flush=True)
        button(page, "Fork from here").last.click()
        expect(composer(page)).not_to_have_attribute("data-composer", ids[1])
        expect(page.get_by_text("answer-5", exact=True)).to_be_visible()
        nested, _, messages = prompt(page, relay, "nested-006", button(page, "Fork from here").count() + 1)
        assert nested not in [source, *ids]
        assert "Branch Beta" in messages and "first-001" in messages and "nested-006" in messages
        assert "later-003" not in messages and "Branch Alpha" not in messages
        rename(page, "Nested branch")
        page.get_by_title("Open parent session", exact=True).click()
        expect(composer(page)).to_have_attribute("data-composer", ids[1])
        expect(page.locator('[data-item-id] button[title="Nested branch"]')).to_be_in_viewport()
        print("nested fork and parent return passed", flush=True)
        page.goto(origin + source_path)
        expect(button(page, "Fork from here")).to_have_count(2)
        button(page.locator("header:has(h1)"), "More actions").click()
        page.get_by_role("menuitem", name="Fork thread", exact=True).click()
        expect(composer(page)).not_to_have_attribute("data-composer", source)
        expect(page.get_by_text("answer-3", exact=True)).to_be_visible()
        whole, _, messages = prompt(page, relay, "whole-007", button(page, "Fork from here").count() + 1)
        assert whole not in [source, nested, *ids]
        assert "later-003" in messages and "first-001" in messages and "whole-007" in messages
        assert "Branch Alpha" not in messages and "Branch Beta" not in messages and "nested-006" not in messages
        assert len(relay.calls) == 7
        print("whole-session fork passed", flush=True)
        page.goto(origin + source_path)
        expect(button(page, "Fork from here")).to_have_count(2)
        expect(button(page, "Model")).to_contain_text("flash")
    assert before == {p.name: p.read_bytes() for p in fixture.iterdir()}
    print("unchanged Cursor fixture passed", flush=True)


def queue_case(browser, home, relay, revoke):
    work = setup(home)
    configure(home, relay.server_port)
    events = []

    def record(frame):
        message = json.loads(frame)
        if message.get("event") != "thread.event":
            return
        data = message["data"]
        event = data["event"]
        if event["type"] == "queue":
            messages = [item["content"][0]["text"] for item in event["messages"]]
            events.append((messages, event["paused"]))
            print("server queue", data["seq"], messages, event["paused"], flush=True)
        if event["type"] == "summary":
            thread = event["thread"]
            print("server status", data["seq"], thread["status"], thread["live"], flush=True)

    new = "/new?" + urlencode({"project": str(work), "agent": "aster", "lang": "en"})
    with desktop(browser, home, work, new) as (page, origin):
        source, _, _ = prompt(page, relay, "original", 1)
        page.on("websocket", lambda ws: ws.on("framereceived", record))
        page.reload()
        expect(composer(page)).to_have_attribute("data-composer", source)
        with page.expect_popup() as tab:
            page.evaluate("url => { window.open(url); }", origin + "/settings/models?lang=en")
        settings = tab.value
        button(settings, "Subscription accounts").click()
        deny = settings.get_by_role("switch", name="Block all account imports")
        expect(deny).not_to_be_checked()
        catalog(page, False, True)
        dismiss(page)
        composer(page).fill("hold-current")
        button(page, "Send").click()
        try:
            assert relay.busy.wait(15)
            composer(page).fill("queued-followup")
            button(page, "Send").click()
            expect(button(page, "Pause queue")).to_be_visible()
            assert len(relay.calls) == 2
            assert events[-1] == (["queued-followup"], False)
            settings.bring_to_front()
            if revoke:
                deny.click()
                expect(deny).to_be_checked()
                expect(deny).to_be_enabled()
            else:
                expect(deny).to_be_enabled()
            page.bring_to_front()
            print("releasing blocked response", flush=True)
        finally:
            relay.release.set()
        if revoke:
            expect(button(page, "Resume queue")).to_be_visible()
            assert events[-1] == (["queued-followup"], True)
            page.reload()
            expect(button(page, "Resume queue")).to_be_visible()
            expect(page.get_by_text("queued-followup", exact=True)).to_be_visible()
            catalog(page, False, False)
            dismiss(page)
            assert len(relay.calls) == 2
            button(page, "Resume queue").click()
        expect(page.get_by_text("answer-3", exact=True)).to_be_visible()
        assert events[-1] == ([], False)
        assert len(relay.calls) == 3
        model, messages = relay.calls[-1]
        assert model == "previous" and "queued-followup" in messages and "original" in messages
        if not revoke:
            assert "hold-current" in messages and "answer-2" in messages
            assert not relay.disconnected.is_set()
        catalog(page, False, not revoke)
        dismiss(page)
        print("queue passed", flush=True)


def rejection_case(browser, home, relay, status):
    work = setup(home)
    configure(home, relay.server_port, True)
    relay.reject = status
    new = "/new?" + urlencode({"project": str(work), "agent": "aster", "lang": "en"})
    with desktop(browser, home, work, new) as (page, _):
        composer(page).fill("hold-current")
        button(page, "Send").click()
        try:
            assert relay.busy.wait(15)
            composer(page).fill("queued-followup")
            button(page, "Send").click()
            expect(button(page, "Pause queue")).to_be_visible()
        finally:
            relay.release.set()
        expect(page.locator("body")).to_contain_text(f"HTTP {status}")
        expect(page.locator("body")).not_to_contain_text("JSON-RPC error")
        expect(page.locator("body")).not_to_contain_text("private-fixture")
        expect(button(page, "Resume queue")).to_be_visible()
        thread = composer(page).get_attribute("data-composer")
        page.reload()
        expect(button(page, "Resume queue")).to_be_visible()
        button(page, "Model").click()
        page.locator('button[role="option"][title="mock/flash"]').click()
        expect(button(page, "Model")).to_have_attribute("aria-description",
            "mock/flash\nCredentials from configuration · 127.0.0.1\nLast loaded model details. Reload models after changing settings.")
        attempts = 11 if status == 503 else 1
        assert [m for m, _ in relay.calls] == ["previous"] * attempts
        assert all("queued-followup" not in body for _, body in relay.calls)
        button(page, "Resume queue").click()
        expect(page.get_by_text(f"answer-{attempts + 2}", exact=True)).to_be_visible()
        assert composer(page).get_attribute("data-composer") == thread
        assert [m for m, _ in relay.calls[attempts:]] == ["flash", "flash"]
        assert "hold-current" in relay.calls[-2][1] and "queued-followup" not in relay.calls[-2][1]
        assert "queued-followup" in relay.calls[-1][1]
        print("rejection recovery passed", status, flush=True)


def transient_case(browser, home, relay, status):
    work = setup(home)
    configure(home, relay.server_port, True)
    relay.reject = status
    relay.temporary = True
    new = "/new?" + urlencode({"project": str(work), "agent": "aster", "lang": "en"})
    with desktop(browser, home, work, new) as (page, _):
        composer(page).fill("transient-test")
        button(page, "Send").click()
        expect(page.get_by_text("answer-2", exact=True)).to_be_visible()
        expect(button(page, "Resume queue")).to_have_count(0)
        assert [m for m, _ in relay.calls] == ["previous", "previous"]
        assert relay.calls[0][1] == relay.calls[1][1]
        print("temporary failure recovered on the selected model", status, flush=True)


def single_retry_case(browser, home, relay, notice=None):
    work = setup(home)
    configure(home, relay.server_port, True)
    relay.reject = 402
    new = "/new?" + urlencode({"project": str(work), "agent": "aster", "lang": "zh"})
    with desktop(browser, home, work, new, notice) as (page, _):
        composer(page).fill("single-prompt")
        button(page, "发送").click()
        if notice is None:
            expect(page.locator("body")).to_contain_text("请检查余额")
        else:
            expect(page.locator("body")).to_contain_text("暂时无法确定原因")
            expect(page.locator("body")).not_to_contain_text("private-fixture")
            if notice == "EPIPE":
                diagnostic = page.locator("details").filter(has_text="EPIPE")
                expect(diagnostic).to_have_count(1)
                assert "EPIPE" not in page.locator("body").inner_text()
                page.get_by_text("技术详情", exact=True).click()
                assert "EPIPE" in page.locator("body").inner_text()
        expect(button(page, "继续发送")).to_be_visible()
        composer(page).fill("separate draft")
        button(page, "模型").click()
        page.locator('button[role="option"][title="mock/flash"]').click()
        expect(button(page, "模型")).to_have_attribute("aria-description",
            "mock/flash\n配置提供的凭据 · 127.0.0.1\n以下为上次加载的模型信息。更改设置后请重新加载模型。")
        assert len(relay.calls) == 1
        button(page, "继续发送").click()
        expect(page.get_by_text("answer-2", exact=True)).to_be_visible()
        expect(composer(page)).to_have_value("separate draft")
        assert [m for m, _ in relay.calls] == ["previous", "flash"]
        assert "single-prompt" in relay.calls[-1][1] and "separate draft" not in relay.calls[-1][1]
        print("single prompt retry passed", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--queue", choices=["control", "revoke"])
    parser.add_argument("--app", choices=["desktop", "work"], default="desktop")
    parser.add_argument("--reject", type=int, choices=[400, 401, 402, 403, 404, 413, 422, 429, 503])
    parser.add_argument("--notice", choices=["empty", "protocol", "diagnostic"])
    parser.add_argument("--single-retry", action="store_true")
    parser.add_argument("--transient", type=int, choices=[429, 503])
    args = parser.parse_args()
    CLIENT = Path("apps", args.app, "target/debug/aster-client").resolve(strict=True)
    if args.app == "work":
        CLIENT_HOME, HOME_KEY, ACL = ".towork/client", "TOWORK_HOME", ".towork/client/towork.acl"
    else:
        CLIENT_HOME, HOME_KEY, ACL = ".aster/client", "ASTER_HOME", ".aster/config.acl"
    with tempfile.TemporaryDirectory() as root, ThreadingHTTPServer(("127.0.0.1", 0), Relay) as endpoint:
        endpoint.calls = []
        endpoint.disconnected = threading.Event()
        endpoint.busy = threading.Event()
        endpoint.release = threading.Event()
        threading.Thread(target=endpoint.serve_forever, daemon=True).start()
        with sync_playwright() as pw:
            chromium = pw.chromium.launch(headless=True)
            print("Chromium", chromium.version)
            if args.transient:
                transient_case(chromium, Path(root).resolve(), endpoint, args.transient)
            elif args.notice:
                notice = {"empty": "", "protocol": "JSON-RPC error -32603: Internal error (private-fixture)",
                          "diagnostic": "EPIPE"}[args.notice]
                single_retry_case(chromium, Path(root).resolve(), endpoint, notice)
            elif args.single_retry:
                single_retry_case(chromium, Path(root).resolve(), endpoint)
            elif args.reject:
                rejection_case(chromium, Path(root).resolve(), endpoint, args.reject)
            elif args.queue:
                queue_case(chromium, Path(root).resolve(), endpoint, args.queue == "revoke")
            else:
                run(chromium, Path(root).resolve(), endpoint)
                assert not endpoint.disconnected.is_set()
            chromium.close()
        endpoint.shutdown()
        assert endpoint.calls
        for _, messages in endpoint.calls:
            assert ("You are ToWork," in messages) == (args.app == "work")
