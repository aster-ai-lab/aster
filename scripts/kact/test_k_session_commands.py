"""Check session commands over real stdio against an isolated local provider."""
import base64
import os
from pathlib import Path
import tempfile
import threading
import unittest

import replay
from session_contracts import Peer
from toolchain import EXE


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires the K pair")
class SessionCommands(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="Aster commands ")
        self.addCleanup(tmp.cleanup)
        model = self.model = replay.ThreadingHTTPServer(("127.0.0.1", 0), replay.Model)
        model.requests = []
        self.addCleanup(model.server_close)
        threading.Thread(target=model.serve_forever, daemon=True).start()
        self.addCleanup(model.shutdown)
        binary = Path(os.environ["ASTER_K_PAIR"]).resolve() / ("aster-acp" + EXE)
        acl = ('default_model="mock/base"\nproviders "mock" { api_key="synthetic" '
               f'base_url="http://127.0.0.1:{model.server_port}/v1" '
               'models "base" {} models "alt" { limit = { context = 0 } } }\n'
               'memory { llm_extraction=false }\n')
        self.binary, self.root, self.acl = binary, Path(tmp.name).resolve(), acl
        self.peer = self.enterContext(Peer(binary, self.root, acl=acl))
        self.sid = self.peer.rpc("session/new", dict(cwd=str(self.peer.workspace), mcpServers=[]))["result"]["sessionId"]

    def prompt(self, text):
        updates = []
        packet = self.peer.rpc("session/prompt", dict(sessionId=self.sid, prompt=[dict(type="text", text=text)]),
                               notifications=updates)
        if "error" in packet:
            return packet["error"]
        self.assertEqual(packet["result"]["stopReason"], "end_turn")
        return "".join(p["params"]["update"]["content"]["text"] for p in updates
                       if p.get("params", {}).get("update", {}).get("sessionUpdate") == "agent_message_chunk")

    def test_switch_and_invalid_id(self):
        self.assertIn("mock/alt", self.prompt("/model mock/alt"))
        error = self.prompt("/model mock/missing")
        self.assertEqual(error["code"], -32602)
        self.assertEqual(error["data"], "unknown model id: mock/missing")
        self.assertIn("mock/alt", self.prompt("/model"))
        self.assertEqual(self.model.requests, [])
        self.prompt("hello")
        self.assertEqual([req["model"] for req in self.model.requests], ["alt"])

    def test_help_and_clear(self):
        help_text = self.prompt("/help")
        self.assertIn("/model [provider/model] - Show or switch the current model", help_text)
        self.assertIn("/compact - Manually trigger context compaction", help_text)
        self.assertIn("/clear - Clear model context and keep saved chat history", help_text)
        self.assertIn("Saved chat history is retained", self.prompt("/clear"))
        self.assertEqual(self.model.requests, [])

    def test_pasted_image_is_retained_by_path(self):
        png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        image = dict(type="image", mimeType="image/png", data=png)
        packet = self.peer.rpc("session/prompt", dict(sessionId=self.sid, prompt=[image]))
        self.assertEqual(packet["result"]["stopReason"], "end_turn")
        self.assertEqual(self.model.requests[-1]["messages"][-1]["content"],
                         [dict(type="image_url", image_url=dict(url="data:image/png;base64," + png))])
        stored, = self.peer.workspace.glob(".aster/sessions/*/*/images/*.png")
        self.assertEqual(stored.read_bytes(), base64.b64decode(png))
        self.prompt("where was the attachment saved?")
        first, _ = [m["content"] for m in self.model.requests[-1]["messages"] if m["role"] == "user"]
        self.assertNotIn(png, first)
        self.assertIn(str(stored.relative_to(self.peer.workspace)), first)

    def test_read_registered_image(self):
        import hashlib
        from test_k_fresh_review import ScriptedModel, tool_delta

        png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        packet = self.peer.rpc("session/prompt", dict(sessionId=self.sid,
                               prompt=[dict(type="image", mimeType="image/png", data=png)]))
        self.assertEqual(packet["result"]["stopReason"], "end_turn")
        work = self.peer.workspace
        stored, = work.glob(".aster/sessions/*/*/images/*.png")
        original = stored.read_bytes()
        self.model.RequestHandlerClass = ScriptedModel

        def request(path, allow=False, name="read"):
            start = len(self.model.requests)
            args = dict(file_path=str(path.relative_to(work)))
            if name == "write":
                args["content"] = "denied"
            def reply(req, i):
                if i == start:
                    return tool_delta([(f"call-{i}", name, args)]), "tool_calls"
                return dict(content="done"), "stop"
            self.model.next_response = reply
            self.assertEqual(self.prompt("check attachment"), "done")
            messages = self.model.requests[start + 1]["messages"]
            result = [m["content"] for m in messages if m["role"] == "tool"][-1]
            if allow:
                self.assertIn("Read image", result)
                self.assertEqual(messages[-1]["content"][-1]["image_url"]["url"], "data:image/png;base64," + png)
            else:
                self.assertNotIn("Read image", result)
                self.assertNotIn("image_url", str(messages[-1]))
                self.assertNotIn("private marker", result)

        request(stored, True)
        request(stored, name="write")
        self.assertEqual(stored.read_bytes(), original)
        request(stored.parent)
        request(stored.parent.parent / "history.k.json")
        changed = original[:-1] + bytes([original[-1] ^ 1])
        unregistered = stored.with_name(hashlib.sha256(changed).hexdigest() + ".png")
        unregistered.write_bytes(changed)
        request(unregistered)
        stored.write_bytes(changed)
        request(stored)
        stored.write_bytes(original + b"private marker")
        request(stored)
        stored.write_bytes(original)
        if os.name == "posix":
            other = work / "other.png"
            stored.rename(other)
            stored.symlink_to(other)
            request(stored)
            stored.unlink()
            other.rename(stored)
        self.peer.close()
        self.peer = self.enterContext(Peer(self.binary, self.root, acl=self.acl))
        loaded = self.peer.rpc("session/load", dict(cwd=str(work), sessionId=self.sid, mcpServers=[]))
        self.assertIn("result", loaded)
        request(stored, True)
        self.sid = self.peer.rpc("session/new", dict(cwd=str(work), mcpServers=[]))["result"]["sessionId"]
        request(stored)

    def test_failed_attempts_survive_restart_without_being_resent(self):
        class RejectFirstThree(replay.Model):
            def do_POST(self):
                if self.server.rejected < 3:
                    self.server.rejected += 1
                    self.rfile.read(int(self.headers["Content-Length"]))
                    self.send_error(403, "private provider detail")
                    return
                super().do_POST()

        self.model.RequestHandlerClass = RejectFirstThree
        self.model.rejected = 0
        for _ in range(3):
            self.assertEqual(self.prompt("repeat")["data"]["http_status"], 403)
        self.prompt("repeat")
        self.peer.close()
        self.peer = self.enterContext(Peer(self.binary, self.root, acl=self.acl))
        events = []
        response = self.peer.rpc("session/load", dict(cwd=str(self.peer.workspace), sessionId=self.sid,
                                                      mcpServers=[]), notifications=events)
        self.assertIn("result", response)
        self.assertNotIn("private provider detail", str(events))
        order = []
        for event in events:
            update = event.get("params", {}).get("update", {})
            if update.get("sessionUpdate") == "user_message_chunk":
                order.append(update["content"]["text"])
            elif update.get("sessionUpdate") == "turn_failed":
                order.append(update["httpStatus"])
        self.assertEqual(order, ["repeat", 403] * 3 + ["repeat"])
        self.assertEqual(len(self.model.requests), 1)
        self.prompt("next")
        self.assertEqual(len(self.model.requests), 2)
        self.assertEqual([m["content"] for m in self.model.requests[-1]["messages"]
                          if m["role"] == "user"], ["repeat", "next"])
