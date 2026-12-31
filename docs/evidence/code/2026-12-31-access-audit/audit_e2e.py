"""End-to-end verification for #410: per-request credential audit & clientAccess audit without secret leakage."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from test_desktop_issue_replay import DesktopReplay

SYNTHETIC_SECRET = "sk-synthetic-secret-never-log-99999"
PROMPT_BODY = "Please reply with a short confirmation only."


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        return

    def do_POST(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        resp = {
            "id": "cmpl-audit-1",
            "object": "chat.completion",
            "choices": [{"index": 0, "message": {"role": "assistant", "content": "ok"}, "finish_reason": "stop"}],
            "usage": {"prompt_tokens": 10, "completion_tokens": 2, "total_tokens": 12},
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


def verify_acp_request_audit():
    acp = Path(os.environ["ASTER_K_PAIR"]).resolve() / "aster-acp"
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        with tempfile.TemporaryDirectory(prefix="aster-audit-acp-") as tmp:
            root = Path(tmp)
            ws = root / "ws"
            ws.mkdir()
            cfg = root / "config.acl"
            cfg.write_text(
                f'default_model = "local/mock"\n'
                f'providers "local" {{\n  api_key = "{SYNTHETIC_SECRET}"\n  base_url = "http://127.0.0.1:{port}/v1"\n  models "mock" {{}}\n}}\n'
                'memory { llm_extraction = false }\n',
                encoding="utf-8",
            )
            env = os.environ.copy()
            env.update(ASTER_HOME=str(root / "home"), ASTER_CONFIG=str(cfg), ASTER_STRICT_ISOLATION="1")
            proc = subprocess.Popen(
                [str(acp)],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                env=env,
                cwd=str(ws),
            )
            try:
                rpc(proc, 1, "initialize", {"protocolVersion": 1, "clientCapabilities": {}})
                sid = rpc(proc, 2, "session/new", {"cwd": str(ws), "mcpServers": []})["sessionId"]
                rpc(proc, 3, "session/prompt", {
                    "sessionId": sid,
                    "prompt": [{"type": "text", "text": PROMPT_BODY}],
                })
            finally:
                proc.stdin.close()
                proc.wait(timeout=10)

            journals = list((ws / ".aster").rglob("*.jsonl"))
            assert journals, "Expected session journal file"
            audits = []
            for j in journals:
                raw = j.read_text(encoding="utf-8")
                assert SYNTHETIC_SECRET not in raw, "Synthetic API key leaked into session journal!"
                for line in raw.splitlines():
                    if not line.strip():
                        continue
                    rec = json.loads(line)
                    if rec.get("type") == "request.audit":
                        payload = json.loads(rec["payload"]) if isinstance(rec.get("payload"), str) else rec.get("payload")
                        assert SYNTHETIC_SECRET not in json.dumps(rec)
                        assert PROMPT_BODY not in json.dumps(rec)
                        audits.append(payload)
            assert audits, "Expected at least one request.audit record in session journal"
            assert audits[0]["model"] == "mock", audits[0]
            assert audits[0]["credential_source"] == "configured", audits[0]
            assert audits[0]["service_host"] == "127.0.0.1", audits[0]
            print("ACP per-request audit verified: model, credential_source, service_host logged without secrets")
    finally:
        server.shutdown()
        server.server_close()


def verify_desktop_access_audit():
    case = DesktopReplay()
    try:
        case.setUp()
        r1 = case.rpc(case.stream, 20, "settings.update", {
            "patch": {
                "strictIsolation": True,
                "clientAccess": {
                    "codex": {"credentials": False, "history": False, "skills": True, "agent": False},
                },
            }
        })
        assert "result" in r1, r1
        r2 = case.rpc(case.stream, 21, "settings.update", {
            "patch": {
                "clientAccess": {
                    "codex": {"credentials": False, "history": False, "skills": False, "agent": False},
                },
            }
        })
        assert "result" in r2, r2
        audit_files = list(case.root.rglob("access-audit.jsonl"))
        assert audit_files, f"Expected access-audit.jsonl under {case.root}"
        text = audit_files[0].read_text(encoding="utf-8")
        assert SYNTHETIC_SECRET not in text
        rows = [json.loads(line) for line in text.splitlines() if line.strip()]
        assert len(rows) >= 2, rows
        assert rows[0]["event"] == "access_policy_updated" and rows[0]["strictIsolation"] is True
        assert rows[0]["clientAccess"]["codex"]["skills"] is True
        assert rows[1]["clientAccess"]["codex"]["skills"] is False
        assert all(isinstance(row["at"], int) and row["at"] > 0 for row in rows)
        print("Desktop access-audit.jsonl verified: grant, strictIsolation, and revocation logged without secrets")
    finally:
        case.doCleanups()


if __name__ == "__main__":
    verify_acp_request_audit()
    verify_desktop_access_audit()
