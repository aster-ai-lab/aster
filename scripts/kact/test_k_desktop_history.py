"""Replay failures and continue a project conversation through real K host restarts."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import threading
import unittest
from urllib.parse import urlsplit

import desktop_host
import replay
from toolchain import EXE


class Model(replay.Model):
    wbufsize = 8192

    def do_POST(self):
        if self.server.failures < 3:
            self.server.failures += 1
            self.rfile.read(int(self.headers["Content-Length"]))
            self.send_error(403, "private fixture error")
        else:
            super().do_POST()


@unittest.skipUnless(os.environ.get("ASTER_K_DESKTOP_HOST") and os.environ.get("ASTER_K_PAIR"),
                     "requires the K desktop host and pair")
class DesktopHistory(unittest.TestCase):
    @contextmanager
    def connected(self):
        with subprocess.Popen([os.environ["ASTER_K_DESKTOP_HOST"], "serve", "--port", "0"],
                              cwd=self.root, env=self.env, stdout=subprocess.PIPE) as proc:
            try:
                endpoint = urlsplit(proc.stdout.readline(8192).decode().strip())
                with socket.create_connection(("127.0.0.1", endpoint.port), timeout=10) as stream:
                    self.stream = stream
                    stream.sendall((
                        f"GET /api/ws HTTP/1.1\r\nHost: 127.0.0.1:{endpoint.port}\r\n"
                        "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
                        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n").encode())
                    header = b""
                    while b"\r\n\r\n" not in header:
                        chunk = stream.recv(4096)
                        self.assertTrue(chunk)
                        header += chunk
                    self.assertIn(b"101 Switching Protocols", header)
                    self.rpc("app.hello", protocolVersion=1, clientName="history", session="test-history")
                    yield
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()

    def rpc(self, method, **params):
        self.seq += 1
        request = json.dumps(dict(method=method, id=self.seq, params=params)).encode()
        reply = desktop_host.send_rpc(self.stream, b"abcd", self.seq, request)
        self.assertNotIn("error", reply)
        return reply["result"]

    def send(self, text, tid=None):
        content = [dict(type="text", text=text)]
        if tid:
            self.rpc("threads.send", threadId=tid, content=content)
        else:
            tid = self.rpc("threads.start", agentId="aster", cwd=str(self.project), content=content)["thread"]["id"]
        for _ in range(100):
            frame = self.stream.recv(2)
            self.assertEqual(len(frame), 2)
            packet = json.loads(desktop_host.read_frame_body(self.stream, frame))
            if packet.get("event") == "thread.completed":
                self.assertEqual(packet["data"]["thread"]["id"], tid)
                return tid
        self.fail("missing completion")

    def check_history(self, tid, prompts):
        opened = self.rpc("threads.open", threadId=tid)
        self.assertEqual(opened["thread"]["cwd"], str(self.project))
        items = self.rpc("threads.items", threadId=tid)["items"]
        self.assertEqual(items, opened["items"])
        self.assertEqual(len({item["id"] for item in items}), len(items))
        users = [item for item in items if item["type"] == "user_message"]
        self.assertEqual([u["content"][0]["text"] for u in users], prompts)
        errors = [item for item in items if item.get("level") == "error"]
        self.assertEqual([e["turnId"] for e in errors], [u["turnId"] for u in users[:3]])
        self.assertTrue(all("403" in e["text"] for e in errors))
        self.assertNotIn("private fixture error", json.dumps(items))

    def test_project_retry_survives_two_restarts(self):
        with tempfile.TemporaryDirectory(prefix="Desktop 回放 ") as tmp, \
                replay.ThreadingHTTPServer(("127.0.0.1", 0), Model) as model:
            model.requests, model.failures = [], 0
            threading.Thread(target=model.serve_forever, daemon=True).start()
            try:
                self.root = Path(tmp).resolve()
                self.project = self.root / "project"
                self.project.mkdir()
                self.seq = 0
                self.env = replay.test_environment(self.root, model.server_port)
                self.env.update(ASTER_DESKTOP_TOKEN="test-history", ASTER_DESKTOP_STATE=str(self.root / "state"),
                                ASTER_ACP_BIN=str(Path(os.environ["ASTER_K_PAIR"]).resolve() / ("aster-acp" + EXE)))
                with Path(self.env["ASTER_CONFIG"]).open("a", encoding="utf-8") as config:
                    config.write("\nmemory { llm_extraction=false }\n")
                prompts = ["again", "selected", "again", "success"]
                with self.connected():
                    self.rpc("projects.add", path=str(self.project))
                    tid = None
                    for text in prompts:
                        tid = self.send(text, tid)
                with self.connected():
                    self.check_history(tid, prompts)
                    self.send("selected", tid)
                with self.connected():
                    self.check_history(tid, prompts + ["selected"])
                self.assertEqual(len(model.requests), 2)
                self.assertEqual([m["content"] for m in model.requests[-1]["messages"] if m["role"] == "user"],
                                 ["success", "selected"])
                snapshot, = self.root.rglob("desktop-items.json")
                snapshot.unlink()
                with self.connected():
                    self.check_history(tid, prompts + ["selected"])
            finally:
                model.shutdown()
