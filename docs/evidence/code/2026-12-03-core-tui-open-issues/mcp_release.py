"""Run MCP Doctor against a loopback legacy SSE server using a released CLI pair."""

import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
from queue import Empty, Queue
import subprocess
import tempfile
import threading


EVENTS = "/legacy/events?exact=1"
MESSAGES = "/legacy/messages?sessionId=fixture"
HTTP = "/streamable/mcp?exact=1"


class Server(BaseHTTPRequestHandler):
    def do_GET(self):
        self.record()
        if self.path != EVENTS:
            return self.send_error(405)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        try:
            self.wfile.write(f"event: endpoint\ndata: {MESSAGES}\n\n".encode())
            self.wfile.flush()
            while not self.server.done.is_set():
                try:
                    data = self.server.replies.get(timeout=0.15)
                except Empty:
                    continue
                self.wfile.write(f"event: message\ndata: {json.dumps(data)}\n\n".encode())
                self.wfile.flush()
        except ConnectionError:
            pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.record(request)
        if self.path not in (MESSAGES, HTTP):
            return self.send_error(405)
        method = request["method"]
        reply = None
        if "id" in request:
            reply = {"jsonrpc": "2.0", "id": request["id"]}
            if method == "initialize":
                reply["result"] = {
                    "protocolVersion": request["params"]["protocolVersion"],
                    "capabilities": {"tools": {}},
                    "serverInfo": {"name": "cli-fixture", "version": "1.0.0"},
                }
            elif method == "tools/list":
                reply["result"] = {
                    "tools": [{"name": "fixture_echo", "inputSchema": {"type": "object", "properties": {}}}],
                }
            else:
                reply["error"] = {"code": -32601, "message": "method not found"}
        if reply and self.path == HTTP:
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps(reply).encode())
        else:
            self.send_response(202)
            self.send_header("Content-Length", "0")
            self.end_headers()
            if reply:
                self.server.replies.put(reply)

    def record(self, request=None):
        self.server.requests.append({
            "http": self.command, "target": self.path, "header": self.headers.get("X-Fixture"),
            "rpc": request.get("method") if request else None,
        })

    def log_message(self, *_):
        pass


def verify(pair, scope, kind):
    with tempfile.TemporaryDirectory(prefix="aster-mcp-doctor-", dir="/private/tmp") as folder, ThreadingHTTPServer(("127.0.0.1", 0), Server) as server:
        root = Path(folder)
        home, project = root / "home", root / "project 空格"
        home.mkdir()
        project.mkdir()
        environment = {
            "HOME": str(home), "ASTER_HOME": str(home / ".aster"), "GROK_HOME": str(home / ".aster"),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TERM": "dumb", "LANG": "en_US.UTF-8",
            "ASTER_DISABLE_GROK_ACCOUNT": "1", "ASTER_DISABLE_CURSOR_ACCOUNT": "1", "ASTER_DISABLE_CODEX_ACCOUNT": "1",
            "GROK_MANAGED_CONFIG": "0",
        }
        server.done, server.replies, server.requests = threading.Event(), Queue(), []
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        url = f"http://127.0.0.1:{server.server_port}" + (EVENTS if kind == "sse" else HTTP)
        steps = []

        def run(*args):
            reply = subprocess.run([pair / "aster", "mcp", *args], cwd=project, env=environment,
                                   capture_output=True, text=True, timeout=24)
            steps.append({"args": args, "exit_code": reply.returncode, "out": reply.stdout, "err": reply.stderr})
            return reply

        try:
            run("add", "--transport", kind, "--scope", scope, "sample", url, "--header", "X-Fixture: legacy-header").check_returncode()
            listed = run("list", "--json")
            listed.check_returncode()
            entry = next(row for row in json.loads(listed.stdout) if row["name"] == "sample")
            assert entry.get("type", "http") == kind and entry["url"] == url
            assert entry["headers"]["X-Fixture"] == "legacy-header"
            result = run("doctor", "sample", "--json")
            doctor = json.loads(result.stdout)
            result.check_returncode()
            assert (doctor["healthy_count"], doctor["failing_count"]) == (1, 0), doctor
            assert doctor["servers"][0]["transport"] == kind
            assert {check["label"] for check in doctor["servers"][0]["checks"] if check["passed"]} >= {
                "handshake OK", "1 tools discovered"
            }
            if kind == "sse":
                assert [row["http"] for row in server.requests if row["target"] == EVENTS] == ["GET"]
                methods = [row["rpc"] for row in server.requests if row["target"] == MESSAGES]
                assert methods == ["initialize", "notifications/initialized", "tools/list"], methods
                assert all(row["header"] == "legacy-header" for row in server.requests if row["target"] in (EVENTS, MESSAGES))
            else:
                methods = [row["rpc"] for row in server.requests if row["http"] == "POST" and row["target"] == HTTP]
                assert methods == ["server/discover", "initialize", "notifications/initialized", "tools/list"], methods
            return {"scope": scope, "transport": kind, "requests": server.requests, "steps": steps}
        finally:
            server.done.set()
            server.shutdown()
            thread.join()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--pair", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    ids = [subprocess.check_output([args.pair / name, "--build-id"], text=True).strip() for name in ("aster", "aster-acp")]
    assert ids[0] == ids[1]
    report = {"build_id": ids[0], "cases": []}
    for scope, kind in (("user", "sse"), ("project", "sse"), ("user", "http")):
        report["cases"].append(verify(args.pair, scope, kind))
        args.out.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        print("PASS", scope, kind, flush=True)


if __name__ == "__main__":
    main()
