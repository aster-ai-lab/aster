"""Exercise terminal SSE handling with a stalled HTTP peer and post-terminal data."""
import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import select
import socket
import tempfile
import threading
import time

from candidate import dump
from session_contracts import Peer
from toolchain import sha
from tool_contracts import send


class Endpoint(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def do_POST(self):
        size = int(self.headers.get("Content-Length", "-1"))
        if not 0 < size <= 8388608:
            return self.send_error(400)
        request = json.loads(self.rfile.read(size))
        if not request.get("stream"):
            data = b'{"choices":[{"index":0,"message":{"role":"assistant","content":"[]"},"finish_reason":"stop"}]}'
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        self.server.calls += 1
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        data = (b'data: {"choices":[{"index":0,"delta":{"content":"alpha"}}]}\n\n'
                b'data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}\n\n'
                b'data: [DONE]\n\n')
        suffix = b'data: {"choices":[{"index":0,"delta":{"content":"forbidden"}}]}\n\n'
        frame = b"%x\r\n" % len(data) + data + b"\r\n"
        if self.server.mode == "extra":
            frame += b"%x\r\n" % len(suffix) + suffix + b"\r\n"
        self.close_connection = True
        start = time.monotonic()
        self.wfile.write(frame)
        self.wfile.flush()
        ready, _, _ = select.select([self.connection], [], [], 2)
        try:
            self.server.closed = bool(ready) and self.connection.recv(1, socket.MSG_PEEK) == b""
        except ConnectionResetError:
            self.server.closed = True
        self.server.wait_ms = round((time.monotonic()-start)*1000, 3)


def run(binary, mode):
    with tempfile.TemporaryDirectory(prefix="aster-end-replay-") as tmp, \
            ThreadingHTTPServer(("127.0.0.1", 0), Endpoint) as server:
        root = Path(tmp).resolve()
        server.calls, server.mode = 0, mode
        server.closed, server.wait_ms = False, None
        thread = threading.Thread(target=server.serve_forever, args=(.02,))
        thread.start()
        try:
            acl = ('default_model="unused/disabled"\nproviders "unused" { api_key="synthetic" '
                   'base_url="http://127.0.0.1:%d/v1" models "disabled" {} }\nmemory {llm_extraction=false}\n'
                   % server.server_port)
            with Peer(binary, root, acl=acl) as peer:
                sid = peer.rpc("session/new", dict(cwd=str(peer.workspace), mcpServers=[]))["result"]["sessionId"]
                peer.request += 1
                send(peer, dict(id=peer.request, method="session/prompt", params=dict(
                    sessionId=sid, prompt=[dict(type="text", text="Return the supplied label.")])))
                answer = ""
                while True:
                    packet = peer.messages.get(timeout=20)
                    if packet.get("id") == peer.request and "result" in packet:
                        stop = packet["result"]["stopReason"]
                        break
                    if packet.get("method") == "session/update":
                        update = packet["params"]["update"]
                        if update["sessionUpdate"] == "agent_message_chunk":
                            answer += update["content"]["text"]
                    elif "id" in packet:
                        raise ValueError("unexpected tool request")
        finally:
            server.shutdown()
            thread.join()
        return dict(mode=mode, calls=server.calls, closed=server.closed, wait_ms=server.wait_ms,
                    stop=stop, unchanged=answer=="alpha",
                    ok=server.calls==1 and server.closed and stop=="end_turn" and answer=="alpha")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("out", type=Path)
    args = parser.parse_args()
    binary = args.binary.resolve(strict=True)
    source = sha(binary)
    args.out.mkdir(parents=True)
    cases = [run(binary, mode) for mode in ("stall", "extra")]
    if sha(binary) != source:
        raise ValueError("changed candidate")
    dump(args.out/"report.json", dict(binary=source, runner=sha(Path(__file__)), live=False,
                                      release_eligible=False, cases=cases))
    print(cases)
    if not all(row["ok"] for row in cases):
        raise ValueError("invalid terminal behavior")
