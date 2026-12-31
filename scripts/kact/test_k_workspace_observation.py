"""Real unattended ACP recovery across the default workspace entry cap."""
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


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires the K pair")
class WorkspaceObservation(unittest.TestCase):
    def test_recovery_across_entry_cap(self):
        with tempfile.TemporaryDirectory(prefix="Observation 工作区 ") as tmp:
            root = Path(tmp).resolve()
            work = root / "workspace"
            work.mkdir()
            # Avoid exercising the unrelated text index during this filesystem test.
            tree = work / "node_modules"
            tree.mkdir()
            for group in range(50):
                folder = tree / str(group)
                folder.mkdir()
                for i in range(1000):
                    (folder / str(i)).touch()
            for limit in (None, 60000):
                for background in (False, True):
                    with self.subTest(limit=limit, background=background):
                        self.run_session(root, work, limit, background)

    def run_session(self, root, work, limit, background):
        finished = threading.Event()

        class Events(list):
            def append(self, packet):
                super().append(packet)
                if packet["params"].get("update", {}).get("sessionUpdate") == "subagent_finished":
                    finished.set()

        def respond(request, index):
            if background:
                if index == 0:
                    args = dict(action="start", name="probe", command="echo observed", execution_timeout_ms=3000)
                    return tool_delta([("start", "background", args)]), "tool_calls"
                finished.wait(25)
                return dict(content="done"), "stop"
            if index in (0, 2):
                return tool_delta([(f"blocked-{index}", "read", dict(file_path=f"../outside-{index}"))]), "tool_calls"
            if index == 1:
                return tool_delta([("check", "bash", dict(command="echo recovery-ok"))]), "tool_calls"
            return dict(content="done"), "stop"

        with replay.ThreadingHTTPServer(("127.0.0.1", 0), ScriptedModel) as model:
            model.requests = []
            model.next_response = respond
            threading.Thread(target=model.serve_forever, daemon=True).start()
            try:
                result = root / f"result-{limit}-{background}.json"
                flags = ("--unattended", "--no-goal-continuation", "--engineering-policy", "none",
                         "--result-file", str(result))
                acl = ('default_model="mock/base"\nproviders "mock" { api_key="synthetic" '
                       f'base_url="http://127.0.0.1:{model.server_port}/v1" models "base" {{}} }}\n'
                       'memory { llm_extraction=false }\n')
                if limit:
                    acl += f"workspace_observation_entries={limit}\n"
                binary = Path(os.environ["ASTER_K_PAIR"]).resolve() / ("aster-acp" + EXE)
                with Peer(binary, root, flags=flags, acl=acl) as peer:
                    sid = peer.rpc("session/new", dict(cwd=str(work), mcpServers=[]))["result"]["sessionId"]
                    packet = peer.rpc("session/prompt", dict(sessionId=sid, prompt=[dict(type="text", text="check")]),
                                      notifications=Events())
                record = json.loads(result.read_text(encoding="utf-8"))
                journal, = (root / "home").rglob(f"{sid}.jsonl")
                rows = [json.loads(line) for line in journal.read_text(encoding="utf-8").splitlines()]
                if background:
                    self.assertTrue(finished.is_set())
                    terminal, = [r["payload"] for r in rows if r["type"] == "background.output"
                                 and r["payload"].get("event") == "exited"]
                    self.assertEqual(terminal["exit_code"], 0)
                    self.assertEqual(terminal["observation_status"], "complete" if limit else "unresolved")
                    self.assertEqual(packet["result"]["stopReason"], "end_turn" if limit else "unresolved")
                    self.assertEqual(record["reason"], "agent_end" if limit else "background_observation_incomplete")
                    if not limit:
                        self.assertIn("entry", terminal["effects"]["reason"])
                    return
                self.assertEqual(packet.get("result", {}).get("stopReason"), "end_turn", packet)
                self.assertEqual(record["outcome"], "succeeded")
                first, check, last = [m["content"] for m in model.requests[3]["messages"] if m["role"] == "tool"]
                for denial in (first, last):
                    self.assertIn("workspace_boundary_escape", denial)
                self.assertIn("recovery-ok", check)
                receipts = [r["payload"]["receipt"] for r in rows if r["type"] == "tool.result"]
                self.assertEqual(json.loads(receipts[1]["output"])["exit_code"], 0)
                obs = receipts[1]["effects"]
                if limit:
                    self.assertEqual(obs["completeness"], "complete")
                else:
                    self.assertEqual(obs["completeness"], "incomplete")
                    self.assertIn("entry", obs["reason"])
                    self.assertIn(obs["reason"], check)
                    self.assertIn("50000", obs["reason"])
            finally:
                model.shutdown()
