"""Disposable Windows system API probes. No model or user profile is accessed."""
import base64
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import socketserver
import ssl
import subprocess
import sys
import tempfile
import threading
import time


CASES = ("normal", "chunked", "redirect", "truncated", "cancel-header", "cancel-body", "private-denied",
         "command", "stop", "http-connect", "socks-connect", "socks-denied", "outside-catalog",
         "websocket", "duplex-split", "duplex-cancel", "duplex-truncated", "duplex-tls")


class Service(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        mode = self.server.mode
        if mode.startswith("duplex-"):
            return self.duplex(mode)
        valid = (self.path == "/" + mode and self.headers.get("Authorization") == "Bearer synthetic"
                 and self.headers.get("Content-Length") == "17" and self.rfile.read(17) == b'{"hello":"world"}')
        self.server.observed.append(mode if valid else "wrong_request")
        if mode == "cancel-header":
            time.sleep(2)
        try:
            self.send_response(307 if mode == "redirect" else 200)
            if mode == "redirect":
                self.send_header("Location", "/unexpected")
                self.send_header("Content-Length", "0")
            elif mode == "chunked":
                self.send_header("Transfer-Encoding", "chunked")
            else:
                self.send_header("Content-Length", "8")
            self.end_headers()
            if mode == "cancel-body":
                time.sleep(2)
            if mode == "chunked":
                self.wfile.write(b"3\r\nACP\r\n5\r\nT-123\r\n0\r\n\r\n")
            elif mode != "redirect":
                self.wfile.write(b"ACP" if mode == "truncated" else b"ACPT-123")
        except OSError:
            pass

    def duplex(self, mode):
        self.request.settimeout(5)
        if (self.path != "/" + mode or self.headers.get("Transfer-Encoding") != "chunked"
                or self.headers.get("Content-Length") or self.rfile.read(10) != b"5\r\nfirst\r\n"):
            self.server.observed.append("wrong_first_chunk")
            return
        self.wfile.write(b"HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n")
        if mode == "duplex-cancel":
            self.server.observed.append(mode)
            time.sleep(2)
            return
        if mode == "duplex-truncated":
            self.server.observed.append(mode)
            self.wfile.write(b"4\r\nas")
            return
        self.wfile.write(b"4;v=1\r\nask:\r")
        if self.rfile.read(11) != b"6\r\nsecond\r\n":
            self.server.observed.append("wrong_second_chunk")
            return
        self.server.observed.append(mode)
        self.wfile.write(b"\n2\r\nok\r\n0\r\n\r\n")

    def websocket_frame(self):
        header = self.rfile.read(2)
        if len(header) != 2 or header[1] < 128 or header[1] > 253:
            return None
        mask = self.rfile.read(4)
        payload = self.rfile.read(header[1] - 128)
        if len(mask) != 4 or len(payload) != header[1] - 128:
            return None
        return header[0], bytes(v ^ mask[i % 4] for i, v in enumerate(payload))

    def do_GET(self):
        self.request.settimeout(5)
        key = self.headers.get("Sec-WebSocket-Key", "")
        if (self.path != "/devtools/browser/probe" or self.headers.get("Upgrade") != "websocket"
                or self.headers.get("Connection") != "Upgrade" or len(base64.b64decode(key, validate=True)) != 16):
            return self.send_error(403)
        accept = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest())
        self.wfile.write(b"HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n"
                         b"Upgrade: websocket\r\nSec-WebSocket-Accept: " + accept + b"\r\n\r\n\x01\x03res")
        if self.websocket_frame() != (0x81, b"probe"):
            self.server.observed.append("wrong_data")
            return
        self.wfile.write(b"\x89\x01?\x80\x05ponse")
        if self.websocket_frame() != (0x8a, b"?") or self.websocket_frame() != (0x88, b""):
            self.server.observed.append("wrong_control")
            return
        self.server.observed.append("websocket")

    def do_CONNECT(self):
        self.server.observed.append("http-connect" if self.path == "en.wikipedia.org:443" else "wrong_destination")
        self.send_error(403)


class Socks(socketserver.StreamRequestHandler):
    def handle(self):
        self.request.settimeout(4)
        if self.rfile.read(3) != b"\x05\x01\x00":
            self.server.observed.append("wrong_handshake")
            return
        if self.server.mode == "socks-denied":
            self.server.observed.append("socks-denied")
            self.wfile.write(b"\x05\xff")
            return
        self.wfile.write(b"\x05\x00")
        name = b"en.wikipedia.org"
        expected = b"\x05\x01\x00\x03" + bytes([len(name)]) + name + b"\x01\xbb"
        if self.rfile.read(len(expected)) != expected:
            self.server.observed.append("wrong_destination")
            return
        self.wfile.write(b"\x05\x00\x00\x01\x7f\x00\x00\x01\x01\xbb")
        # Only check the record type. The peer closes without completing TLS.
        self.server.observed.append("socks-connect" if self.rfile.read(1) == b"\x16" else "missing_tls")


class SelfSigned(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.settimeout(6)
        try:
            with self.server.ctx.wrap_socket(self.request, server_side=True) as peer:
                self.server.observed.append("accepted_test_cert" if peer.recv(1) else "duplex-tls")
        except (ssl.SSLError, OSError):
            self.server.observed.append("duplex-tls" if self.server.hello else "no_handshake")


def check(command, work, mode, identity):
    socks = mode.startswith("socks-") or mode == "outside-catalog"
    handler = SelfSigned if mode == "duplex-tls" else Socks if socks else Service
    with (ThreadingHTTPServer if handler is Service else socketserver.ThreadingTCPServer)(
            ("127.0.0.1", 0), handler) as service:
        service.mode, service.observed = mode, []
        if handler is SelfSigned:
            service.ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            service.ctx.load_cert_chain(identity)
            service.hello = False
            service.ctx.set_servername_callback(lambda *_: setattr(service, "hello", True))
        service.daemon_threads = True
        thread = threading.Thread(target=service.serve_forever, args=(.02,), daemon=True)
        thread.start()
        try:
            proc = subprocess.run([*command, mode, str(service.server_address[1])], cwd=work, capture_output=True,
                                  stdin=subprocess.DEVNULL, timeout=40)
        finally:
            service.shutdown()
            thread.join()
        try:
            result = json.loads(proc.stdout)
        except ValueError:
            result = {}
        expected = [] if mode in ("private-denied", "outside-catalog", "command", "stop") else [mode]
        ok = (proc.returncode == 0 and bool(result) and service.observed == expected
              and not (work / "orphan").exists())
        return dict(case=mode, ok=ok, status=proc.returncode, outcome=result, observations=service.observed)


def run(command):
    rows = []
    with tempfile.TemporaryDirectory() as temp:
        identity = Path(temp) / "isolated.pem"
        identity.write_bytes(sys.stdin.buffer.read(16384))
        identity.chmod(0o600)
        for mode in CASES:
            folder = Path(temp) / mode
            folder.mkdir()
            rows.append(check(command, folder, mode, identity))
            print(json.dumps(rows[-1], allow_nan=False), flush=True)
    return all(row["ok"] for row in rows)


if __name__ == "__main__":
    binary = Path(sys.argv[1]).resolve(strict=True)
    raise SystemExit(int(not run(([] if os.name == "nt" else ["/usr/lib/wine/wine64"]) + [binary])))
