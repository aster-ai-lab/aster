"""Use a loopback account API to verify exactly what the K client publishes."""
from contextlib import ExitStack
from http.server import ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest

import replay
from test_k_tui_host import Service
from toolchain import EXE

if os.name == "posix":
    from k_bombadil_slash import Terminal, LEAVE
    from k_tui_screen import Screen


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires paired K CLI")
class Sharing(unittest.TestCase):
    def setUp(self):
        self.stack = self.enterContext(ExitStack())
        self.home = Path(self.stack.enter_context(tempfile.TemporaryDirectory())).resolve() / "home"
        self.pair = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True)
        self.server = self.stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), Service))
        self.calls = self.server.calls = []
        self.replies = self.server.replies = []
        threading.Thread(target=self.server.serve_forever, args=(0.01,), daemon=True).start()
        self.stack.callback(self.server.shutdown)
        self.host = f"http://127.0.0.1:{self.server.server_port}"
        self.auth = dict(GROK_DEPLOYMENT_KEY="test-deployment", GROK_CLI_CHAT_PROXY_BASE_URL=self.host + "/v1",
                         GROK_AGENT_ID="test-agent", GROK_CODE_WEB_URL=self.host + "/web/")
        self.sid = "bca758f0-5e42-426f-b410-7bafc82a23b0"
        self.profile = (200, {"userId": "sample"})
        self.url = self.host + "/web/build/share/id_123"
        self.success = [self.profile, (201, {}), (200, {}), (200, dict(permissionId="id_123"))]

    def fixture(self):
        self.home.mkdir()
        self.env = replay.test_environment(self.home, 0)
        self.env.update(self.auth)
        self.index = self.home / ".aster/sessions/example" / self.sid
        self.index.mkdir(parents=True)
        summary = dict(info=dict(id=self.sid, cwd=str(self.home)), generated_title="Build report",
                       num_messages=2, session_kind="headless", current_model_id="mock/gpt")
        (self.index / "summary.json").write_text(json.dumps(summary))
        with (self.index / "updates.jsonl").open("w") as sink:
            for kind, text in (("user_message_chunk", "visible question"),
                               ("agent_thought_chunk", "internal-only"), ("agent_message_chunk", "final")):
                update = dict(sessionUpdate=kind, content=dict(type="text", text=text), _meta=dict(extra="internal-only"))
                params = dict(sessionId=self.sid, update=update, _meta=dict(promptId="internal-only"))
                sink.write(json.dumps(dict(method="session/update", params=params)) + "\n")

    def invoke(self, *items, status=1):
        result = subprocess.run([self.pair / ("aster" + EXE), "share", *items], cwd=self.home,
                                env=self.env, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, status, (result.stdout, result.stderr))
        for secret in (b"internal-only", b"test-deployment", b"service-private-message"):
            self.assertNotIn(secret, result.stdout + result.stderr)
        if status:
            self.assertFalse(result.stdout)
        return result

    def verify_calls(self, sid, prompt):
        root = "/v1/sessions/" + sid
        self.assertEqual([call[:2] for call in self.calls], [("GET", "/v1/user"), ("PUT", root),
                         ("POST", root + "/data"), ("POST", root + "/share")])
        self.assertEqual({call[2] for call in self.calls}, {"Bearer test-deployment"})
        _, upsert, upload, share = [c[3] for c in self.calls]
        self.assertIsNone(share)
        self.assertEqual(upsert["agentId"], "test-agent")
        self.assertEqual(upsert["session"]["status"], "active")
        self.assertEqual(upsert["session"]["metadata"], upload["metadata"])
        self.assertNotIn("internal-only", json.dumps(upload))
        self.assertEqual(upload["metadata"]["total_messages"], len(upload["messages"]))
        events = [json.loads(entry["content"]) for entry in upload["messages"]]
        self.assertTrue(all(event["method"] == "session/update" and event["params"]["sessionId"] == sid
                            for event in events))
        self.assertEqual(events[0]["params"]["update"], {
            "sessionUpdate": "user_message_chunk", "content": {"type": "text", "text": prompt}})
        return [event["params"]["update"]["content"]["text"] for event in events]

    def test_cli_upload_is_scoped_text_only_and_prints_the_returned_link(self):
        self.fixture()
        self.replies.extend(self.success)
        result = self.invoke(self.sid, status=0)
        self.assertEqual(result.stdout.decode(), self.url + "\n")
        self.assertEqual(self.verify_calls(self.sid, "visible question"), ["visible question", "final"])
        self.assertEqual(self.calls[1][3]["session"]["title"], "Build report")

    def test_cli_empty_unknown_and_unauthenticated_fail_before_network(self):
        self.fixture()
        self.invoke(status=2)
        self.invoke(self.sid, "other", status=2)
        self.invoke("../" + self.sid)
        del self.env["GROK_DEPLOYMENT_KEY"]
        self.assertIn(b"Sign in", self.invoke(self.sid).stderr)
        self.env.update(self.auth)
        (self.index / "updates.jsonl").write_bytes(b"")
        self.assertIn(b"No messages", self.invoke(self.sid).stderr)
        self.assertFalse(self.calls)

    def test_zdr_denial_and_malformed_policy_never_send_content(self):
        self.fixture()
        for profile in [(401, {}), (403, {}), (500, {}), (200, {}), (200, dict(userId="a", teamBlockedReasons=4)),
                        (200, dict(userId="a", teamBlockedReasons=["BLOCKED_REASON_NO_LOGS"])),
                        (200, dict(userId="a", teamBlockedReasons=["BLOCKED_REASON_NO_LOGS_MODERATED"]))]:
            self.replies.append(profile)
            self.invoke(self.sid)
            self.assertEqual(self.calls, [("GET", "/v1/user", "Bearer test-deployment", None)])
            self.calls.clear()

    def test_failed_or_oversized_upload_cannot_create_a_link(self):
        self.fixture()
        for step, code in [(1, 403), (2, 413), (2, 500), (3, 404)]:
            self.replies.extend(self.success[:step] + [(code, {"error": "service-private-message"})])
            self.invoke(self.sid)
            self.assertEqual(len(self.calls), step + 1)
            self.calls.clear()
        for permission in ("", "../other", "x\nmalformed", "a#b"):
            self.replies.extend(self.success[:3] + [(200, {"permissionId": permission})])
            self.invoke(self.sid)
            self.assertEqual(len(self.calls), 4)
            self.calls.clear()

    def interactive(self):
        self.term = Terminal(self.stack, self.pair, self.home)
        self.term.env.update(self.auth)
        self.view = Screen(self.term.master, 40, 135)
        self.view.pending = self.term.start()
        self.view.observe("", "mock/gpt", "Type a message")
        self.sid = self.term.sid

    def stop(self):
        self.term.turn(b"/exit\r", LEAVE)
        self.assertEqual(self.term.proc.wait(timeout=10), 0)
        self.term.close()

    def prompt(self, text):
        self.view.observe(text, text)
        self.view.observe("\r", replay.CHUNKS[0], "Add a follow-up")

    @unittest.skipUnless(os.name == "posix", "requires fullscreen terminal")
    def test_preview_requires_confirmation_and_rejects_changes(self):
        self.interactive()
        self.view.observe("/share\r", "Share conversation", "No messages to share yet")
        self.view.observe("\x1b", "Type a message")
        self.prompt("review the message")
        self.view.observe("/share\r", "review the message", "y upload and share")
        self.view.observe("n", "Add a follow-up")
        self.assertFalse(self.calls)
        self.view.observe("/share\r", "review the message", "y upload and share")
        summary, = (self.home / ".aster/sessions").glob("*/" + self.sid + "/summary.json")
        data = json.loads(summary.read_bytes())
        data["generated_title"] = "Edited in the other process"
        summary.write_text(json.dumps(data))
        self.view.observe("y", "conversation changed")
        self.view.observe("\x1b", "Add a follow-up")
        self.assertFalse(self.calls)
        self.replies.extend(self.success)
        self.view.observe("/share\r", "Edited in the other process", "Anyone with the link", "y upload and share")
        self.view.observe("y", "Share link", self.url)
        self.view.observe("\x1b", "Add a follow-up")
        self.stop()
        messages = self.verify_calls(self.sid, "review the message")
        self.assertIn(replay.CHUNKS[0], messages[1])
        self.assertEqual(len([r for r in self.term.model.requests if r.get("stream")]), 1)

    @unittest.skipUnless(os.name == "posix", "requires fullscreen terminal")
    def test_approved_share_rechecks_retention_and_skips_private_tool_material(self):
        self.interactive()
        self.prompt("share only this")
        history, = self.term.work.glob(f".aster/sessions/*/{self.sid}/history.k.json")
        data = json.loads(history.read_bytes())
        data["messages"].insert(1, {"role": "tool", "content": "internal-only"})
        data["messages"][-1].update(tool_calls=[{"arguments": "internal-only"}], reasoning_content="internal-only")
        history.write_text(json.dumps(data))
        self.replies.append((200, dict(userId="one", teamBlockedReasons=["BLOCKED_REASON_NO_LOGS"])))
        screen = self.view.observe("/share\r", "share only this", "y upload and share")
        self.assertNotIn("internal-only", screen)
        self.view.observe("y", "sharing is disabled")
        self.view.observe("\x1b", "Add a follow-up")
        self.assertEqual(len(self.calls), 1)
        self.calls.clear()
        self.replies.extend(self.success)
        self.view.observe("/share\r", "share only this", "y upload and share")
        self.view.observe("y", self.url)
        self.view.observe("\x1b", "Add a follow-up")
        self.stop()
        self.assertEqual(len(self.verify_calls(self.sid, "share only this")), 2)
