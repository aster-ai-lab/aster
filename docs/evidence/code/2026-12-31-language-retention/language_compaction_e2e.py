"""End-to-end stdio ACP test: Chinese multi-turn English tool output + compaction keeps zh-CN."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = Path(__file__).resolve().parents[4]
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
            # First turn: call read tool on an English file
            msg = {
                "role": "assistant",
                "content": "",
                "tool_calls": [{
                    "id": "call_read_1",
                    "type": "function",
                    "function": {"name": "read", "arguments": json.dumps({"file_path": "english_notes.txt"})},
                }],
            }
            finish = "tool_calls"
        elif idx == 2:
            msg = {"role": "assistant", "content": "已读取英文文档，核心结论如下。"}
            finish = "stop"
        elif idx == 3:
            # Manual compaction call
            msg = {"role": "assistant", "content": "摘要：用户要求用中文总结 english_notes.txt 的核心内容。"}
            finish = "stop"
        else:
            msg = {"role": "assistant", "content": "好的，已按中文继续跟进。"}
            finish = "stop"
        resp = {
            "id": f"cmpl-{idx}",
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
        with tempfile.TemporaryDirectory(prefix="aster-lang-413-") as tmp:
            root = Path(tmp)
            ws = root / "ws"
            ws.mkdir()
            (ws / "english_notes.txt").write_text(
                "English technical specification: latency budget is 50ms. Do not regress throughput.\n",
                encoding="utf-8",
            )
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
                created = rpc(proc, 2, "session/new", {
                    "cwd": str(ws),
                    "mcpServers": [],
                    "_meta": {"asterHost": {"outputLanguage": "zh-CN"}},
                })
                sid = created["sessionId"]
                rpc(proc, 3, "session/prompt", {
                    "sessionId": sid,
                    "prompt": [{"type": "text", "text": "请帮我读取 english_notes.txt 并用中文总结"}],
                })
                rpc(proc, 4, "_aster/compact_conversation", {
                    "sessionId": sid,
                })
                rpc(proc, 5, "session/prompt", {
                    "sessionId": sid,
                    "prompt": [{"type": "text", "text": "ok"}],
                })
            finally:
                proc.stdin.close()
                proc.wait(timeout=10)
    finally:
        server.shutdown()
        server.server_close()

    assert len(requests_log) == 4, f"Expected 4 model requests, got {len(requests_log)}"
    # Request 1 & 2: initial turn + post-English-tool turn
    for idx in (0, 1):
        sys_msg = requests_log[idx]["messages"][0]["content"]
        assert "zh-CN" in sys_msg, f"Request {idx+1} missing zh-CN system language: {sys_msg[-200:]}"
    # Request 3: compaction prompt MUST preserve zh-CN
    compact_sys = requests_log[2]["messages"][0]["content"]
    assert "Write the summary in zh-CN" in compact_sys, f"Compaction missing zh-CN instruction: {compact_sys}"
    assert "preserve the user's preferred response language (zh-CN)" in compact_sys, compact_sys
    # Request 4: short neutral follow-up ("ok") after compaction MUST still keep zh-CN
    followup_sys = requests_log[3]["messages"][0]["content"]
    assert "Keep the language fixed to zh-CN" in followup_sys, f"Post-compaction follow-up lost zh-CN: {followup_sys[-200:]}"
    print("E2E passed: multi-turn English tool output + /compact + neutral follow-up preserved zh-CN")


if __name__ == "__main__":
    main()
