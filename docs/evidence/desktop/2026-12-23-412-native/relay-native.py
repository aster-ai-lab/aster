"""Run native_local against the local ACP binary and an isolated model relay."""

import http.server
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading


MARKERS = ["first-001", "second-002", "third-003-branch", "third-003-child", "third-003-parent"]
calls = []


class Relay(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        messages = json.dumps(request["messages"])
        markers = [key for key in MARKERS if key in messages]
        print("request", markers, flush=True)
        calls.append(markers)
        chunks = []
        for delta, finish in [({"role": "assistant", "content": "fixture-response"}, None), ({}, "stop")]:
            chunk = {
                "id": "test",
                "object": "chat.completion.chunk",
                "created": 1,
                "model": request["model"],
                "choices": [{"index": 0, "delta": delta, "finish_reason": finish}],
            }
            chunks.append("data: " + json.dumps(chunk) + "\n\n")
        body = ("".join(chunks) + "data: [DONE]\n\n").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def main():
    test, agent = (str(Path(p).resolve(strict=True)) for p in sys.argv[1:])
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Relay) as server, tempfile.TemporaryDirectory() as temp:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        root = Path(temp).resolve()
        home = root / "home"
        work = root / "workspace 甲"
        for path in [home, work, home / "tmp"]:
            path.mkdir()
        config = root / "config.acl"
        config.write_text(
            '''default_model = "mock/previous"
import_accounts = []
project_doc_max_bytes = 0
memory { llm_extraction = false }
providers "mock" {
 protocol = "openai"
 base_url = "http://127.0.0.1:%d/v1"
 api_key = "local-only-fixture"
 models "previous" {}
}
''' % server.server_port,
            encoding="utf-8",
        )
        env = {
            "PATH": os.environ["PATH"],
            "HOME": str(home),
            "TMPDIR": str(home / "tmp"),
            "ASTER_HOME": str(home / ".aster"),
            "ASTER_STATE_HOME": str(home / ".state"),
            "ASTER_LOG_DIR": str(home / "logs"),
            "CASE_ACP": agent,
            "CASE_CONFIG": str(config),
            "CASE_DIR": str(work),
        }
        subprocess.run([test, "--nocapture"], check=True, env=env, cwd=work, timeout=120)
        server.shutdown()
        for expected in [
            ["first-001", "third-003-branch"],
            ["first-001", "third-003-child"],
            ["first-001", "second-002", "third-003-parent"],
        ]:
            assert expected in calls, (expected, calls)
        print("Independent branch contexts verified")


if __name__ == "__main__":
    main()
