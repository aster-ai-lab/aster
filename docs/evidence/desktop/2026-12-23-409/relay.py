"""Run a local ACP model switch against a loopback-only OpenAI fixture on macOS."""

import json
import os
import signal
import subprocess
import sys
import tempfile
import threading
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


class Relay(BaseHTTPRequestHandler):
    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.calls.append(request)
        print("relay", request["model"], len(request["messages"]))
        chunks = []
        for delta, finish in [({"role": "assistant", "content": "fixture-response"}, None), ({}, "stop")]:
            chunk = {
                "id": "test", "object": "chat.completion.chunk", "created": 1,
                "model": request["model"],
                "choices": [{"index": 0, "delta": delta, "finish_reason": finish}],
            }
            chunks.append(f"data: {json.dumps(chunk)}\n\n")
        body = ("".join(chunks) + "data: [DONE]\n\n").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def rpc(process, method, **params):
    request = {"jsonrpc": "2.0", "id": 1, "method": method, "params": params}
    process.stdin.write(json.dumps(request) + "\n")
    process.stdin.flush()
    for line in process.stdout:
        message = json.loads(line)
        if message.get("id") == 1 and "method" not in message:
            assert "error" not in message, message
            return message["result"]
    raise RuntimeError(f"ACP closed during {method}")


def check(binary, root, stack):
    server = stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), Relay))
    server.calls = []
    threading.Thread(target=server.serve_forever, daemon=True).start()
    stack.callback(server.shutdown)
    home = root / "home"
    work = root / "project 甲"
    work.mkdir()
    (home / "tmp").mkdir(parents=True)
    config = root / "config.acl"

    def launch(extra):
        config.write_text(f'''
default_model = "mock/previous"
import_accounts = []
project_doc_max_bytes = 0
memory {{ llm_extraction = false }}
providers "mock" {{
  protocol = "openai"
  base_url = "http://127.0.0.1:{server.server_port}/v1"
  api_key = "synthetic"
  models "previous" {{}}
  {extra}
}}
providers "missing" {{
  protocol = "openai"
  base_url = "http://127.0.0.1:{server.server_port}/v1"
  api_key = env("MISSING_TEST_KEY")
  models "no-key" {{}}
}}
''', encoding="utf-8")
        env = {
            "PATH": os.environ["PATH"], "HOME": str(home), "TMPDIR": str(home / "tmp"),
            "ASTER_HOME": str(home / ".aster"), "ASTER_STATE_HOME": str(home / ".state"),
            "ASTER_LOG_DIR": str(home / "logs"),
        }
        process = stack.enter_context(subprocess.Popen(
            [binary, "--desktop-catalog", "--cwd", work, "--config", config],
            cwd=work, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, encoding="utf-8",
        ))
        stack.callback(process.kill)
        init = rpc(process, "initialize", protocolVersion=1, clientCapabilities={})
        models = init["_meta"]["modelState"]["availableModels"]
        ids = {model["modelId"] for model in models}
        assert "mock/previous" in ids and "missing/no-key" not in ids
        assert ("mock/flash" in ids) == bool(extra)
        return process

    def send(process, session, text):
        result = rpc(process, "session/prompt", sessionId=session, prompt=[{"type": "text", "text": text}])
        assert result["stopReason"] == "end_turn", result

    args = {"cwd": str(work), "mcpServers": []}
    old = launch("")
    sessions = [rpc(old, "session/new", **args)["sessionId"] for _ in range(2)]
    send(old, sessions[0], "hello-409")
    new = launch('models "flash" {}')
    for session in sessions:
        loaded = rpc(new, "session/load", **args, sessionId=session, _meta={"aster/sessionModelId": "mock/flash"})
        assert loaded["models"]["currentModelId"] == "mock/flash"
        assert "missing/no-key" not in json.dumps(loaded)
        assert old.poll() is None
    for model in ["mock/previous", "mock/flash"]:
        rpc(new, "session/set_model", sessionId=sessions[1], modelId=model)
    assert len(server.calls) == 1
    send(new, sessions[0], "new-turn-409")
    assert [request["model"] for request in server.calls] == ["previous", "flash"]
    history = json.dumps(server.calls[-1]["messages"])
    assert all(text in history for text in ["hello-409", "fixture-response", "new-turn-409"])
    print("two session loads, two model switches and two prompts passed")


if __name__ == "__main__":
    signal.signal(signal.SIGALRM, lambda *_: sys.exit("ACP test timed out"))
    signal.alarm(90)
    with tempfile.TemporaryDirectory() as temp, ExitStack() as stack:
        check(Path(sys.argv[1]).resolve(), Path(temp), stack)
