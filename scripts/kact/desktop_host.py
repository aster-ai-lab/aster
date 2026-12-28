"""Build and smoke-test the K Desktop Host transport entry point."""

from __future__ import annotations

import argparse
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

# Xcode's system Python on macOS can be older than the K build tooling.
if sys.version_info < (3, 11):
    raise SystemExit("K Desktop Host builds require Python 3.11 or newer")

from toolchain import ROOT, TARGET, install


SOURCE = ROOT / "k/apps/aster-desktop/main.k"
OUTPUT = ROOT / "target/k-desktop-host" / ("aster-desktop-host.exe" if TARGET.startswith("win32") else "aster-desktop-host")
BUILD_ID = "unpaired-k-desktop-development"


def build() -> Path:
    OUTPUT.parent.mkdir(parents=True, exist_ok=True)
    compiler = install()
    with tempfile.TemporaryDirectory(dir=OUTPUT.parent) as temp:
        candidate = Path(temp) / OUTPUT.name
        subprocess.run([str(compiler), "build", str(SOURCE), "-o", str(candidate), "--offline"],
                       cwd=ROOT, check=True)
        probe = subprocess.check_output([str(candidate), "--build-id"], cwd=ROOT, text=True).strip()
        if probe != BUILD_ID:
            raise RuntimeError(f"unexpected K Desktop Host build id: {probe!r}")
        os.replace(candidate, OUTPUT)
    return OUTPUT


def smoke(binary: Path) -> None:
    port: int
    token = "desktop-host-smoke-token"
    product = os.environ.get("ASTER_DESKTOP_PRODUCT", "Aster")
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    environment = os.environ.copy()
    environment["ASTER_DESKTOP_TOKEN"] = token
    environment["ASTER_DESKTOP_PRODUCT"] = product
    web_root = ROOT / "apps/desktop/apps/web/dist"
    if (web_root / "index.html").is_file():
        environment["ASTER_WEB_ROOT"] = str(web_root)
    process = subprocess.Popen([str(binary), "--port", str(port)], cwd=ROOT, env=environment,
                               stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    try:
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{port}/api/health", timeout=0.5) as response:
                    body = response.read().decode()
                if '"ok":true' not in body or BUILD_ID not in body:
                    raise RuntimeError(f"unexpected health response: {body}")
                local = urllib.request.Request(
                    f"http://127.0.0.1:{port}/api/auth/local",
                    data=(f'{{"token":"{token}"}}').encode(),
                    headers={"Content-Type": "application/json"}, method="POST")
                with urllib.request.urlopen(local, timeout=0.5) as response:
                    if response.status != 200 or token not in response.read().decode():
                        raise RuntimeError("K local authentication failed")
                session = urllib.request.Request(
                    f"http://127.0.0.1:{port}/api/auth/session",
                    headers={"Authorization": "Bearer " + token})
                with urllib.request.urlopen(session, timeout=0.5) as response:
                    if response.status != 200:
                        raise RuntimeError("K session authentication failed")
                if environment.get("ASTER_WEB_ROOT"):
                    with urllib.request.urlopen(f"http://127.0.0.1:{port}/", timeout=0.5) as response:
                        if b"<!doctype html" not in response.read(4096).lower():
                            raise RuntimeError("K static UI fallback failed")
                websocket_smoke(port, token, product)
                return
            except (OSError, urllib.error.URLError):
                time.sleep(0.05)
        detail = process.stderr.read().decode(errors="replace")
        raise RuntimeError(f"K Desktop Host did not become ready: {detail}")
    finally:
        process.terminate()
        try:
            process.wait(timeout=2)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


def websocket_smoke(port: int, token: str, product: str) -> None:
    with socket.create_connection(("127.0.0.1", port), timeout=2) as connection:
        connection.sendall((
            f"GET /api/ws HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n"
            "Upgrade: websocket\r\nConnection: Upgrade\r\n"
            "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
            "\r\n"
        ).encode())
        header = b""
        while b"\r\n\r\n" not in header:
            header += connection.recv(4096)
        if b"101 Switching Protocols" not in header:
            raise RuntimeError(f"unexpected WebSocket upgrade: {header!r}")
        mask = b"abcd"
        payload = b'{"id":0,"method":"app.ping","params":{}}'
        masked = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
        connection.sendall(bytes((0x81, 0x80 | len(payload))) + mask + masked)
        frame = connection.recv(2)
        body = read_frame_body(connection, frame).decode()
        if '"code":"bad_request"' not in body:
            raise RuntimeError(f"unauthenticated RPC was accepted: {body}")
        payload = f'{{"id":1,"method":"app.hello","params":{{"protocolVersion":1,"clientName":"k-host-smoke","session":"{token}"}}}}'.encode()
        masked = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
        connection.sendall(bytes((0x81, 0x80 | len(payload))) + mask + masked)
        frame = connection.recv(2)
        if len(frame) != 2 or frame[0] != 0x81:
            raise RuntimeError(f"unexpected WebSocket reply header: {frame!r}")
        body = read_frame_body(connection, frame).decode()
        if f'"product":"{product}"' not in body or '"core":"k"' not in body:
            raise RuntimeError(f"unexpected app.hello response: {body}")
        payload = b'{"id":2,"method":"threads.list","params":{}}'
        masked = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
        connection.sendall(bytes((0x81, 0x80 | len(payload))) + mask + masked)
        frame = connection.recv(2)
        if len(frame) != 2 or frame[0] != 0x81:
            raise RuntimeError(f"unexpected threads.list reply header: {frame!r}")
        body = read_frame_body(connection, frame).decode()
        if '"threads"' not in body:
            raise RuntimeError(f"unexpected threads.list response: {body}")
        for request_id, method, marker in (
            (3, "agents.list", '"agents"'),
            (4, "projects.list", '"projects"'),
            (5, "settings.get", '"idleReleaseMinutes"'),
            (6, "fs.list", '"entries"'),
            (7, "workspace.readFile", '"kind":"text"'),
            (8, "threads.open", '"queuePaused"'),
            (9, "threads.items", '"hasMore"'),
            (10, "threads.turns", '"turns"'),
        ):
            params = "{}"
            if method == "workspace.readFile":
                params = '{"path":"k/apps/aster-desktop/main.k"}'
            elif method == "threads.open":
                params = '{"threadId":"aster:smoke"}'
            elif method in {"threads.items", "threads.turns"}:
                params = '{"threadId":"aster:smoke"}'
            payload = f'{{"id":{request_id},"method":"{method}","params":{params}}}'.encode()
            masked = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
            connection.sendall(bytes((0x81, 0x80 | len(payload))) + mask + masked)
            frame = connection.recv(2)
            if len(frame) != 2 or frame[0] != 0x81:
                raise RuntimeError(f"unexpected {method} reply header: {frame!r}")
            body = read_frame_body(connection, frame).decode()
            if marker not in body:
                raise RuntimeError(f"unexpected {method} response: {body}")


def read_frame_body(connection: socket.socket, frame: bytes) -> bytes:
    size = frame[1] & 0x7F
    if size == 126:
        size = struct.unpack("!H", connection.recv(2))[0]
    elif size == 127:
        size = struct.unpack("!Q", connection.recv(8))[0]
    data = b""
    while len(data) < size:
        data += connection.recv(size - len(data))
    return data


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=("build", "smoke"))
    args = parser.parse_args()
    binary = build()
    if args.action == "smoke":
        smoke(binary)
    print(binary)


if __name__ == "__main__":
    main()
