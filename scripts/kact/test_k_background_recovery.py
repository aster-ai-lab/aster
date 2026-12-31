"""Use a clean background exit and an unreadable directory to exercise ACP recovery."""
import hashlib
import json
import os
from pathlib import Path
import tempfile
import threading
import unittest

import replay
from session_contracts import Peer
from test_k_fresh_review import ScriptedModel, tool_delta
from toolchain import EXE


@unittest.skipUnless(os.name == "posix" and os.geteuid() != 0 and os.environ.get("ASTER_K_PAIR"),
                     "requires an unprivileged POSIX K pair")
class BackgroundRecovery(unittest.TestCase):
    def test_recover(self):
        self.check_close(True)

    def test_persistent_gap(self):
        self.check_close(False)

    def test_changed_large_file(self):
        self.check_close(True, large=True)

    def check_close(self, recover, *, large=False):
        finished = threading.Event()

        class Events(list):
            def append(self, packet):
                super().append(packet)
                update = packet["params"].get("update", {})
                if update.get("sessionUpdate") == "retry_state" and recover:
                    blocked.chmod(0o700)
                if update.get("sessionUpdate") == "subagent_finished":
                    finished.set()

        def respond(request, index):
            if index == 0:
                args = dict(action="start", name="probe", command="./observe.sh", execution_timeout_ms=3000)
                return tool_delta([("start", "background", args)]), "tool_calls"
            if index == 1:
                finished.wait(5)
            if index == 2:
                return tool_delta([("check", "bash", dict(command="grep -x once marker"))]), "tool_calls"
            return dict(content="attempt complete"), "stop"

        with tempfile.TemporaryDirectory(prefix="ACP recovery ") as tmp, \
                replay.ThreadingHTTPServer(("127.0.0.1", 0), ScriptedModel) as model:
            model.requests = []
            model.next_response = respond
            threading.Thread(target=model.serve_forever, daemon=True).start()
            root = Path(tmp).resolve()
            result = root / "result.json"
            flags = ("--unattended", "--no-goal-continuation", "--engineering-policy", "none",
                     "--result-file", str(result))
            binary = Path(os.environ["ASTER_K_PAIR"]).resolve() / ("aster-acp" + EXE)
            acl = ('default_model="mock/base"\nproviders "mock" { api_key="synthetic" '
                   f'base_url="http://127.0.0.1:{model.server_port}/v1" '
                   'models "base" {} }\nmemory { llm_extraction=false }\n')
            blocked = root / "workspace" / "blocked"
            try:
                with Peer(binary, root, flags=flags, acl=acl) as peer:
                    work = peer.workspace
                    blocked.mkdir()
                    command = work / "observe.sh"
                    script = "#!/bin/sh\necho once >> marker\n"
                    if large:
                        with (work / "dataset").open("wb") as data:
                            data.truncate(33 * 1024 * 1024)
                        script += "echo changed >> dataset\n"
                    else:
                        script += "chmod 000 blocked\n"
                    command.write_text(script, encoding="utf-8")
                    command.chmod(0o700)
                    sid = peer.rpc("session/new", dict(cwd=str(work), mcpServers=[]))["result"]["sessionId"]
                    events = Events()
                    packet = peer.rpc("session/prompt", dict(sessionId=sid, prompt=[dict(type="text", text="check")],
                                      _meta=dict(asterExecutionObservation=1, promptId="background")), notifications=events)
                self.assertTrue(finished.is_set(), str(model.requests[-1]["messages"][-1])[:300])
                self.assertEqual((work / "marker").read_text(encoding="utf-8"), "once\n")
                updates = [p["params"]["update"] for p in events if "update" in p["params"]]
                if not large:
                    retry, = [u for u in updates if u.get("sessionUpdate") == "retry_state"]
                    self.assertEqual(retry["observation_attempts"], 3)
                terminal, = [u for u in updates if u.get("sessionUpdate") == "subagent_finished"]
                self.assertEqual(terminal["exitCode"], 0)
                if not large:
                    self.assertEqual(terminal["observation_attempts"], 4)
                self.assertEqual(terminal["observation_status"], "complete" if recover else "unresolved")
                self.assertEqual(packet["result"]["stopReason"], "end_turn" if recover else "unresolved")
                closed, = [p["params"] for p in events if p["params"].get("kind") == "run-closed"]
                self.assertEqual(closed["status"], "completed" if recover else "unresolved")
                record = json.loads(result.read_text(encoding="utf-8"))
                self.assertEqual(record["outcome"], "succeeded" if recover else "failed")
                self.assertEqual(record["reason"], "agent_end" if recover else "background_observation_incomplete")
                journal, = root.rglob("*.jsonl")
                rows = [json.loads(line) for line in journal.read_text(encoding="utf-8").splitlines()]
                exit_fact, = [r["payload"] for r in rows if r["type"] == "background.output" and r["payload"]["event"] == "exited"]
                self.assertTrue(exit_fact["process_settled"] and exit_fact["execution_future_released"])
                if recover:
                    if large:
                        entry, = [e for e in exit_fact["effects"]["changes"] if e["path"] == "dataset"]
                        with (work / "dataset").open("rb") as data:
                            digest = hashlib.file_digest(data, "sha256").hexdigest()
                        self.assertEqual(entry["after"]["content_digest"], "sha256:" + digest)
                    self.assertIn("marker", str(exit_fact["effects"]["changes"]))
                    self.assertIn("verification.bound", [r["type"] for r in rows])
                    self.assertIn("grep -x once marker", str(model.requests[-1]["messages"]))
                    checks = [m["content"] for m in model.requests[-1]["messages"] if m["role"] == "tool"]
                    self.assertIn("Tool exit code: 0", checks[-1])
                    self.assertIn("once", checks[-1])
                else:
                    self.assertNotIn("turn.complete", [r["type"] for r in rows])
            finally:
                if blocked.exists():
                    blocked.chmod(0o700)
                model.shutdown()
