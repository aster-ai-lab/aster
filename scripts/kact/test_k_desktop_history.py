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
import history_contracts as history
from session_contracts import Peer
import replay
from toolchain import EXE


def legacy_question_history(workspace, sid):
    journal = history.facts_path(workspace, sid)
    rows = [json.loads(line) for line in journal.read_text(encoding="utf-8").splitlines()]

    raw = bytearray(journal.read_bytes())

    def fact(kind, payload):
        seq = len(rows) + 1
        rows.append(dict(seq=seq, type=kind, key=f"legacy-{seq}", cause=None, payload=payload))
        raw.extend(history.compact(rows[-1]) + b"\n")

    messages = [f"prompt {i}" for i in range(118)]
    for index, text in enumerate(messages):
        fact("user.message", {"text": text})
        if index == 60:
            for cycle in (0, 1, 3):
                if cycle == 3:
                    fact("model.turn", {"kind": "question", "text": "Continue?"})
                    fact("question.answered", {"text": "continue"})
                call = {"id": f"ls-{cycle}", "name": "ls", "args": {"path": "."}}
                fact("model.turn", {"kind": "tool", "call": call})
                if cycle == 3:
                    fact("tool.prepared", {"prepared": {
                        "schema": "aster.code.tool-prepared.v1", "tool_name": "ls",
                        "identity": {"turn": 61, "cycle": 3, "batch_index": 0, "tool_call_id": call["id"]},
                        "original_args_digest": "sha256:" + "0" * 64,
                        "effective_args_digest": "sha256:" + "0" * 64, "recovery": "replay_safe",
                    }})
                fact("tool.result", {"toolCallId": call["id"], "ok": True, "output": "done"})
        fact("model.turn", {"kind": "text", "text": "reply"})
        fact("turn.complete", {"terminal": "narrative", "log_cut": history.source_cut(rows),
                               "log_byte_len": len(raw)})
    journal.write_bytes(raw)
    return messages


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
class DesktopHostCase(unittest.TestCase):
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
                    yield proc
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()

    def request(self, method, **params):
        self.seq += 1
        request = json.dumps(dict(method=method, id=self.seq, params=params)).encode()
        return desktop_host.send_rpc(self.stream, b"abcd", self.seq, request)

    def rpc(self, method, **params):
        reply = self.request(method, **params)
        self.assertNotIn("error", reply)
        return reply["result"]

    def send(self, text, tid=None, *, model=None):
        content = [dict(type="text", text=text)]
        if tid:
            self.rpc("threads.send", threadId=tid, content=content)
        else:
            params = {"options": {"model": model}} if model else {}
            tid = self.rpc("threads.start", agentId="aster", cwd=str(self.project), content=content, **params)["thread"]["id"]
        for _ in range(100):
            frame = self.stream.recv(2)
            self.assertEqual(len(frame), 2)
            packet = json.loads(desktop_host.read_frame_body(self.stream, frame))
            if packet.get("event") == "thread.completed":
                self.assertEqual(packet["data"]["thread"]["id"], tid)
                return tid
        self.fail("missing completion")


class DesktopHistory(DesktopHostCase):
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

    def test_catalog_reports_invalid_limit_and_accepts_zero(self):
        with tempfile.TemporaryDirectory(prefix="Catalog 配置 ") as tmp:
            self.root = Path(tmp).resolve()
            self.seq = 0
            self.env = replay.test_environment(self.root, 9)
            self.env.update(ASTER_DESKTOP_TOKEN="test-history", ASTER_DESKTOP_STATE=str(self.root / "state"),
                            ASTER_ACP_BIN=str(Path(os.environ["ASTER_K_PAIR"]).resolve() / ("aster-acp" + EXE)))
            config = Path(self.env["ASTER_CONFIG"])
            acl = ('default_model="local/base"\nproviders "local" { api_key="private-fixture" '
                   'base_url="http://127.0.0.1:9/v1" models "base" {} '
                   'models "extra" { limit = { context = 0, output = 2048 } } }\n')
            config.write_text(acl, encoding="utf-8")
            with self.connected():
                options = self.rpc("agents.options", agentId="aster")["options"]
                model = next(o for o in options if o["id"] == "model")
                self.assertEqual(model["currentValue"], "local/base")
                self.assertIn("local/extra", json.dumps(model["choices"]))
                for field in ("context", "output"):
                    bad = acl.replace(field + " = " + ("0" if field == "context" else "2048"), field + " = -1")
                    config.write_text(bad, encoding="utf-8")
                    reply = self.request("agents.options", agentId="aster")
                    self.assertIn("error", reply)
                    message = reply["error"]["message"]
                    for part in (config.name, "local/extra", "limit." + field):
                        self.assertIn(part, message)
                    self.assertNotIn("private-fixture", json.dumps(reply))
                    self.assertEqual(config.read_text(encoding="utf-8"), bad)
                config.write_text(acl, encoding="utf-8")
                self.assertEqual(self.rpc("agents.options", agentId="aster")["options"], options)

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

    def test_legacy_question_history_and_read_only_recovery(self):
        with tempfile.TemporaryDirectory(prefix="Legacy 历史 ") as tmp:
            self.root = Path(tmp).resolve()
            self.project = self.root / "workspace"
            self.seq = 0
            binary = Path(os.environ["ASTER_K_PAIR"]).resolve() / ("aster-acp" + EXE)
            self.env = replay.test_environment(self.root, 9)
            self.env.update(ASTER_DESKTOP_TOKEN="test-history", ASTER_DESKTOP_STATE=str(self.root / "state"),
                            ASTER_ACP_BIN=str(binary))
            params = dict(cwd=str(self.project), mcpServers=[])
            with Peer(binary, self.root) as peer:
                sid = peer.rpc("session/new", params)["result"]["sessionId"]
            expected = legacy_question_history(self.project, sid)
            journal = history.facts_path(self.project, sid)
            with Peer(binary, self.root) as peer:
                events = []
                result = peer.rpc("session/load", dict(params, sessionId=sid), notifications=events)["result"]
                self.assertNotIn("recoveryError", result.get("_meta", {}))
                updates = [e["params"]["update"] for e in events if e.get("method") == "session/update"]
                self.assertEqual([u["content"]["text"] for u in updates if u["sessionUpdate"] == "user_message_chunk"],
                                 expected)
            tid = "aster:" + sid
            with self.connected():
                self.rpc("projects.add", path=str(self.project))
                for damaged in (False, True):
                    if damaged:
                        raw = journal.read_bytes()
                        self.assertEqual(raw.count(b'"cycle":3'), 1)
                        journal.write_bytes(raw.replace(b'"cycle":3', b'"cycle":4'))
                    before = journal.read_bytes()
                    opened = self.rpc("threads.open", threadId=tid)
                    self.assertEqual(opened["thread"]["resumable"], not damaged)
                    users = [x["content"][0]["text"] for x in opened["items"] if x["type"] == "user_message"]
                    self.assertEqual(users, expected)
                    if damaged:
                        self.assertIn("read-only", opened["items"][-1]["text"])
                        packet = self.request("threads.send", threadId=tid, content=[dict(type="text", text="stop")])
                        self.assertIn("read-only", packet["error"]["message"])
                    self.assertEqual(journal.read_bytes(), before)
