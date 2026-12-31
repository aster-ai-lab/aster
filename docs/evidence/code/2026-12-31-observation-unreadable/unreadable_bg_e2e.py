"""End-to-end stdio ACP test for #431: unchanged chmod 000 file in small workspace does not break background observation."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ACP = Path(os.environ["ASTER_K_PAIR"]).resolve() / "aster-acp"
requests_log = []


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        return

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])).decode("utf-8"))
        requests_log.append(body)
        idx = len(requests_log)
        if idx == 1:
            msg = {
                "role": "assistant",
                "content": "",
                "tool_calls": [{
                    "id": "call_bg_1",
                    "type": "function",
                    "function": {
                        "name": "background",
                        "arguments": json.dumps({
                            "action": "start",
                            "name": "update",
                            "command": "printf done-after-bg > work.txt",
                        }),
                    },
                }],
            }
            finish = "tool_calls"
        elif idx == 2:
            msg = {
                "role": "assistant",
                "content": "",
                "tool_calls": [{
                    "id": "call_bg_2",
                    "type": "function",
                    "function": {
                        "name": "background",
                        "arguments": json.dumps({"action": "wait", "name": "update", "timeout_ms": 5000}),
                    },
                }],
            }
            finish = "tool_calls"
        else:
            msg = {"role": "assistant", "content": "Background command completed and verified."}
            finish = "stop"
        resp = {
            "id": f"cmpl-bg-{idx}",
            "object": "chat.completion",
            "choices": [{"index": 0, "message": msg, "finish_reason": finish}],
            "usage": {"prompt_tokens": 20, "completion_tokens": 10, "total_tokens": 30},
        }
        payload = json.dumps(resp).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


def rpc(proc, req_id, method, params):
    proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params}) + "\n")
    proc.stdin.flush()
    while True:
        line = proc.stdout.readline()
        if not line:
            raise RuntimeError(f"ACP EOF waiting for {method}")
        frame = json.loads(line)
        if frame.get("id") == req_id:
            if "error" in frame:
                raise RuntimeError(f"{method} failed: {frame['error']}")
            return frame["result"]


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        with tempfile.TemporaryDirectory(prefix="aster-bg-431-") as tmp:
            root = Path(tmp)
            ws = root / "ws"
            ws.mkdir()
            locked = ws / "locked.dat"
            locked.write_text("unchanged-unreadable", encoding="utf-8")
            locked.chmod(0)
            (ws / "work.txt").write_text("initial", encoding="utf-8")
            try:
                cfg = root / "config.acl"
                cfg.write_text(
                    f'default_model = "local/mock"\n'
                    f'providers "local" {{\n  api_key = "synthetic"\n  base_url = "http://127.0.0.1:{port}/v1"\n  models "mock" {{}}\n}}\n'
                    'memory { llm_extraction = false }\n',
                    encoding="utf-8",
                )
                env = os.environ.copy()
                env.update(ASTER_HOME=str(root / "home"), ASTER_CONFIG=str(cfg), ASTER_STRICT_ISOLATION="1")
                proc = subprocess.Popen(
                    [str(ACP)],
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    env=env,
                    cwd=str(ws),
                )
                try:
                    rpc(proc, 1, "initialize", {"protocolVersion": 1, "clientCapabilities": {}})
                    sid = rpc(proc, 2, "session/new", {
                        "cwd": str(ws),
                        "mcpServers": [],
                    })["sessionId"]
                    rpc(proc, 20, "session/set_mode", {
                        "sessionId": sid,
                        "modeId": "yolo",
                    })
                    result = rpc(proc, 3, "session/prompt", {
                        "sessionId": sid,
                        "prompt": [{"type": "text", "text": "Run the background update"}],
                    })
                    assert result.get("stopReason") == "end_turn", result
                finally:
                    proc.stdin.close()
                    proc.wait(timeout=10)
                assert (ws / "work.txt").read_text(encoding="utf-8") == "done-after-bg"
                journals = list((ws / ".aster").rglob("*.jsonl"))
                assert journals
                raw = "\n".join(j.read_text(encoding="utf-8") for j in journals)
                assert '"completeness":"complete"' in raw or '"observation":"complete"' in raw, raw[-800:]
                assert "Background workspace observation is incomplete" not in raw, raw[-800:]
                print("E2E passed: background command completed cleanly with unchanged chmod 000 file in small workspace")
            finally:
                locked.chmod(0o600)
    finally:
        server.shutdown()
        server.server_close()


if __name__ == "__main__":
    main()
