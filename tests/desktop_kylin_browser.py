"""Exercise Desktop's embedded Web UI and a disposable ACP agent in Chromium."""

import json
import select
import subprocess
import sys
import tempfile
from contextlib import contextmanager
from pathlib import Path
from urllib.parse import urlencode, urlsplit

SESSION = "fixture411"
PROMPTS = ("请检查项目。", "继续验证。")
REPLIES = ("项目已检查。", "第二轮已完成。")


def agent(root):
    def send(**body):
        print(json.dumps({"jsonrpc": "2.0", **body}), flush=True)

    history = root / "history.json"
    for line in sys.stdin:
        request = json.loads(line)
        if "id" not in request:
            continue
        method = request.get("method")
        params = request.get("params", {})
        if method == "initialize":
            result = {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}
        elif method == "session/new":
            if history.exists() or Path(params["cwd"]) != root / "项目 411":
                raise ValueError("Unexpected project or duplicate session")
            history.write_text("[]", encoding="utf-8")
            result = {"sessionId": SESSION}
        elif method in ("session/load", "session/prompt") and params["sessionId"] == SESSION:
            messages = json.loads(history.read_text(encoding="utf-8"))
            if method == "session/load":
                (root / "loaded").touch()
                for message in messages:
                    send(method="session/update", params=message)
                result = {}
            else:
                index = len(messages) // 2
                if params["prompt"][0]["text"] != PROMPTS[index]:
                    raise ValueError("Prompt changed")
                for role, text in (("user", PROMPTS[index]), ("agent", REPLIES[index])):
                    messages.append({"sessionId": SESSION, "update": {
                        "sessionUpdate": role + "_message_chunk",
                        "content": {"type": "text", "text": text},
                    }})
                history.write_text(json.dumps(messages), encoding="utf-8")
                send(method="session/update", params=messages[-1])
                result = {"stopReason": "end_turn"}
        else:
            send(id=request["id"], error={"code": -32601, "message": "Unsupported"})
            continue
        send(id=request["id"], result=result)


@contextmanager
def serve(binary, root):
    env = {"HOME": str(root), "ASTER_HOME": str(root), "PATH": "/usr/bin:/bin:/usr/local/bin"}
    with subprocess.Popen(
        [binary, "serve", "--port", "0"], cwd=root, env=env,
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    ) as host:
        try:
            if not select.select([host.stdout], [], [], 30)[0]:
                raise TimeoutError("Desktop startup timeout")
            endpoint = urlsplit(host.stdout.readline(512).decode("utf-8").strip())
            if (endpoint.scheme != "http" or endpoint.hostname != "127.0.0.1"
                    or not endpoint.port or not endpoint.fragment.startswith("token=")):
                raise ValueError("Desktop did not return a local URL")
            yield endpoint
        finally:
            host.terminate()
            try:
                host.wait(timeout=15)
            except subprocess.TimeoutExpired:
                host.kill()
                raise


def exercise(page, endpoint, route, index):
    page.route("**/*", lambda r: r.continue_()
               if urlsplit(r.request.url).netloc == endpoint.netloc else r.abort())
    errors = []
    page.on("pageerror", lambda _: errors.append("renderer"))
    page.goto(endpoint._replace(path=route.path, query=route.query).geturl(), wait_until="domcontentloaded")
    answers = page.locator("[data-quote-source][data-find-text]")
    if index == 0:
        page.get_by_text("Fixture411", exact=True).first.wait_for()
    else:
        answers.filter(has_text=REPLIES[0]).first.wait_for()
    composer = page.locator("textarea[data-composer]").first
    composer.click()
    text = PROMPTS[index]
    page.context.new_cdp_session(page).send("Input.imeSetComposition", {
        "text": text, "selectionStart": len(text), "selectionEnd": len(text),
    })
    page.keyboard.insert_text(text)
    if composer.input_value() != text:
        raise ValueError("Chinese composition was not committed exactly once")
    page.get_by_role("button", name="Send", exact=True).click()
    answers.filter(has_text=REPLIES[index]).first.wait_for()
    path = urlsplit(page.url).path
    if not path.startswith("/t/") or (index and path != route.path):
        raise ValueError("Thread route changed")
    page.reload(wait_until="domcontentloaded")
    for reply in REPLIES[:index + 1]:
        answers.filter(has_text=reply).first.wait_for()
    if errors:
        raise ValueError("Uncaught page error")
    return urlsplit(path)


def run(binary):
    from playwright.sync_api import sync_playwright

    with tempfile.TemporaryDirectory() as tmp, sync_playwright() as pw:
        root = Path(tmp).resolve()
        project = root / "项目 411"
        project.mkdir()
        config = {"customAcpAgents": [{
            "id": SESSION, "name": "Fixture411", "command": "python3",
            "args": [str(Path(__file__).resolve()), "--agent", str(root)],
        }]}
        (root / "config.json").write_text(json.dumps(config), encoding="utf-8")
        query = urlencode({"agent": SESSION, "lang": "en", "project": str(project)})
        route = urlsplit("/new?" + query)
        browser = pw.chromium.launch(headless=True)
        try:
            for index in range(2):
                (root / "loaded").unlink(missing_ok=True)
                with serve(binary.resolve(), root) as endpoint:
                    page = browser.new_page(locale="en-US", service_workers="block")
                    route = exercise(page, endpoint, route, index)
                    page.context.close()
            if not (root / "loaded").is_file():
                raise ValueError("No ACP load after restart")
            print(f"Chromium {browser.version} passed two Chinese prompts, two reloads and a restart")
        finally:
            browser.close()


if __name__ == "__main__":
    if sys.argv[1] == "--agent":
        agent(Path(sys.argv[2]))
    else:
        try:
            run(Path(sys.argv[1]))
        except Exception as error:
            raise SystemExit(f"Browser test failed ({type(error).__name__})") from None
