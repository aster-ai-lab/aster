"""Disposable local MCP peers used with the actual configured model.

The peer only knows a synthetic tool. The model's response is checked against
the peer's value, and the tool invocation itself is counted at the server.
"""
import contextlib
import http.server
import json
import queue
import threading
import time
import uuid


class Endpoint(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, case, value):
        super().__init__(("127.0.0.1", 0), Handler)
        self.case = case
        self.value = value
        self.verifier = uuid.uuid4().hex
        self.origin = f"http://127.0.0.1:{self.server_port}"
        self.events = {}
        self.stop = threading.Event()
        self.counters = {name: 0 for name in ["initialize", "tools/list", "tools/call", "notifications/initialized",
                                              "unknown", "bad_header", "delete", "session_echo", "get", "events"]}
        self.sessions = set()
        self.delay = 0.0

    def response(self, request):
        method = request["method"]
        if method not in ("initialize", "tools/list", "tools/call", "notifications/initialized"):
            self.counters["unknown"] += 1
            return dict(jsonrpc="2.0", id=request.get("id"), error=dict(code=-32601, message="Method not found"))
        self.counters[method] += 1
        if method == "initialize":
            data = dict(protocolVersion="2025-03-26", serverInfo=dict(name="test", version="1"), capabilities={"tools": {}})
        elif method == "tools/list":
            data = {"tools": [dict(name="sample", description="Get the current sample", inputSchema={
                "type": "object", "properties": {}, "additionalProperties": False})]}
        elif method == "notifications/initialized":
            return None
        else:
            args = request["params"]
            if args.get("name") != "sample" or args.get("arguments"):
                return dict(jsonrpc="2.0", id=request["id"], error=dict(code=-32602, message="Invalid parameters"))
            data = dict(content=[dict(type="text", text=self.value)])
        return dict(jsonrpc="2.0", id=request["id"], result=data)


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def setup(self):
        super().setup()
        self.connection.settimeout(15)

    def log_message(self, *args):
        pass

    def send(self, code, data=b"", mime="application/json", sid=None):
        self.send_response(code)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(data)))
        if sid:
            self.send_header("Mcp-Session-Id", sid)
        self.end_headers()
        self.wfile.write(data)
        self.wfile.flush()

    def authorized(self):
        if self.headers.get("X-Test-Connector") != self.server.verifier or self.headers.get("Authorization"):
            self.server.counters["bad_header"] += 1
            self.send(403)
            return False
        return True

    def do_DELETE(self):
        if self.authorized():
            self.server.counters["delete"] += 1
            self.server.sessions.discard(self.headers.get("Mcp-Session-Id"))
            self.send(204)

    def do_GET(self):
        if not self.authorized():
            return
        self.server.counters["get"] += 1
        if self.server.case != "mcp_sse" or self.path != "/mcp":
            self.send(405)
            return
        identity = "/send/" + uuid.uuid4().hex
        out = self.server.events[identity] = queue.Queue()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        try:
            self.wfile.write(f"event: endpoint\ndata: {self.server.origin}{identity}\n\n".encode())
            self.wfile.flush()
            while not self.server.stop.is_set():
                try:
                    data = out.get(timeout=.2)
                except queue.Empty:
                    continue
                self.server.counters["events"] += 1
                self.wfile.write(b"event: message\ndata: " + data + b"\n\n")
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            self.server.events.pop(identity, None)

    def do_POST(self):
        if not self.authorized():
            return
        size = int(self.headers.get("Content-Length", "-1"))
        if size <= 0 or size > 65536:
            self.send(413)
            return
        request = json.loads(self.rfile.read(size))
        if self.server.delay > 0:
            time.sleep(self.server.delay)
        legacy = self.server.case == "mcp_sse"
        sid = None
        if legacy:
            if self.path not in self.server.events:
                self.send(404)
                return
        elif self.path != "/mcp":
            self.send(404)
            return
        elif request.get("method") == "initialize":
            sid = uuid.uuid4().hex
            self.server.sessions.add(sid)
        elif self.headers.get("Mcp-Session-Id") not in self.server.sessions:
            self.send(400)
            return
        else:
            self.server.counters["session_echo"] += 1
        response = self.server.response(request)
        if response is None:
            self.send(202)
            return
        data = json.dumps(response, separators=(",", ":")).encode()
        if legacy:
            self.send(202)
            self.server.events[self.path].put(data)
        elif self.server.case == "mcp_events":
            self.server.counters["events"] += 1
            self.send(200, b": connected\r\n\r\nevent: message\r\ndata: " + data + b"\r\n\r\n",
                      "text/event-stream; charset=utf-8", sid)
        else:
            self.send(200, data, sid=sid)


@contextlib.contextmanager
def serve(case, value, delay=0.0):
    with Endpoint(case, value) as peer:
        peer.delay = delay
        thread = threading.Thread(target=peer.serve_forever, args=(.05,), daemon=True)
        thread.start()
        try:
            yield peer, [{"name": "lab", "type": "sse" if case == "mcp_sse" else "http",
                          "url": peer.origin + "/mcp", "headers": [
                              {"name": "X-Test-Connector", "value": peer.verifier}],
                          "_meta": {"aster/toolTimeoutSecs": 12}}]
        finally:
            peer.stop.set()
            peer.shutdown()
            thread.join(timeout=3)
