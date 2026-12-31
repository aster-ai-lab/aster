"""Drive the native K Desktop Host, ACP child and local provider over their real transports."""
import base64
import json
import sys
import os
from pathlib import Path
import shlex
import socket
import tempfile
import threading
import time
import unittest

import replay
import test_desktop_codex_probe as desktop
from tool_contracts import Playback, Spec
from toolchain import EXE


@unittest.skipUnless(desktop.HOST.is_file() and os.environ.get("ASTER_K_PAIR"), "requires K Host and pair")
class DesktopReplay(unittest.TestCase):
    start_host = desktop.CodexProbe.start_host
    stop_host = staticmethod(desktop.CodexProbe.stop_host)
    rpc = staticmethod(desktop.CodexProbe.rpc)

    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="Desktop 回放 ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.model = replay.ThreadingHTTPServer(("127.0.0.1", 0), replay.Model)
        self.model.requests = []
        self.addCleanup(self.model.server_close)
        threading.Thread(target=self.model.serve_forever, daemon=True).start()
        self.addCleanup(self.model.shutdown)
        self.workspace = self.root / "project"
        self.workspace.mkdir()
        self.env = replay.test_environment(self.root, self.model.server_port)
        with Path(self.env["ASTER_CONFIG"]).open("a", encoding="utf-8") as config:
            config.write("\nmemory { llm_extraction=false }\n")
        self.env["ASTER_ACP_BIN"] = str(Path(os.environ["ASTER_K_PAIR"]).resolve() / ("aster-acp" + EXE))
        self.connect()

    def connect(self):
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        self.host, self.stream = self.start_host(None, self.root, self.root / "state", port,
                                                  configured=False, acp_env=self.env, cwd=self.root)
        self.addCleanup(self.stream.close)
        hello = self.rpc(self.stream, 1, "app.hello", {
            "protocolVersion": 1, "clientName": "replay-test", "session": "codex-probe-token",
        })
        self.assertEqual(hello["result"]["core"], "k")

    def send(self, seq, text, thread=None, *, after_start=None, model=None):
        content = [{"type": "text", "text": text}] if isinstance(text, str) else text
        params = {"content": content, "options": {"model": model} if model else {}}
        if thread is None:
            params.update(agentId="aster", cwd=str(self.workspace))
        else:
            params.update(threadId=thread)
        packet = self.rpc(self.stream, seq, "threads.send" if thread else "threads.start", params)
        self.assertNotIn("error", packet)
        if thread is None:
            thread = packet["result"]["thread"]["id"]
        if after_start:
            after_start()
        for _ in range(100):
            event = desktop.read_frame(self.stream)
            if event.get("event") == "thread.completed":
                self.assertEqual(event["data"]["thread"]["id"], thread)
                return thread
        self.fail("missing thread.completed")

    def test_repeated_read_explains_why_the_turn_stopped(self):
        class Repeat(Playback):
            def do_POST(self):
                self.server.count += 1
                self.server.sent = int(self.server.count > 8)
                self.server.active = Spec(str(self.server.count), "read", {"file_path": "fixture.txt"})
                super().do_POST()

        self.model.RequestHandlerClass = Repeat
        self.model.count, self.model.outputs, self.model.debug = 0, [], False
        (self.workspace / "fixture.txt").write_text("stable\n", encoding="utf-8")
        tid = self.send(2, "read fixture")
        items = self.rpc(self.stream, 3, "threads.items", {"threadId": tid})["result"]["items"]
        notice, = [i["text"] for i in items if i["type"] == "notice" and i["level"] == "error"]
        self.assertIn("repeated tool calls", notice)
        self.assertIn("different", notice)

    def test_repeated_outside_writes_finish_with_text(self):
        from test_k_fresh_review import ScriptedModel, tool_delta

        target = self.root / "outside.txt"
        summary = "授权目录后请手动重试。"

        def next_response(request, index):
            if index < 2:
                return tool_delta([(str(index), "write", {
                    "file_path": str(target), "content": str(index),
                })]), "tool_calls"
            return {"role": "assistant", "content": summary}, "stop"

        self.model.RequestHandlerClass = ScriptedModel
        self.model.next_response = next_response
        tid = self.send(2, "write outside")
        self.assertFalse(target.exists())
        self.assertEqual(len(self.model.requests), 3)
        final = self.model.requests[-1]
        self.assertFalse(final.get("tools"))
        results = [m["content"] for m in final["messages"] if m["role"] == "tool"]
        self.assertEqual(sum("workspace_boundary_escape" in text for text in results), 2)
        items = self.rpc(self.stream, 3, "threads.items", {"threadId": tid})["result"]["items"]
        self.assertIn(summary, json.dumps(items, ensure_ascii=False))
        self.assertFalse(any(i["type"] == "notice" and i["level"] == "error" for i in items))

    @unittest.skipIf(os.name == "nt", "POSIX launcher for a two-turn ACP budget")
    def test_repeated_outside_writes_explain_manual_recovery(self):
        self.stream.close()
        self.stop_host(self.host)
        wrapper = self.root / "limited-acp"
        wrapper.write_text(
            f"#!/bin/sh\nexec {shlex.quote(self.env['ASTER_ACP_BIN'])} --max-turns 2 \"$@\"\n",
            encoding="utf-8")
        wrapper.chmod(0o700)
        self.env["ASTER_ACP_BIN"] = str(wrapper)
        self.connect()
        target = self.root / "outside.txt"

        class Repeat(Playback):
            def do_POST(self):
                self.server.count += 1
                self.server.sent = int(self.server.count > 8)
                self.server.active = Spec(str(self.server.count), "write", {
                    "file_path": str(target), "content": str(self.server.count),
                })
                super().do_POST()

        self.model.RequestHandlerClass = Repeat
        self.model.count, self.model.outputs, self.model.debug = 0, [], False
        tid = self.send(2, "write outside")
        self.assertFalse(target.exists())
        items = self.rpc(self.stream, 3, "threads.items", {"threadId": tid})["result"]["items"]
        notice, = [i["text"] for i in items if i["type"] == "notice" and i["level"] == "error"]
        self.assertIn("refusals", notice)
        self.assertIn("manually", notice)
        self.assertNotIn("Internal error", notice)

    @unittest.skipIf(os.name == "nt", "POSIX inline interpreter command")
    def test_yolo_inline_review_is_one_time(self):
        self.model.RequestHandlerClass = Playback
        marker = self.workspace / "consent"
        command = """python3 -c 'open("consent","a").write("x")'"""
        tid = None
        previous = None
        for key, decision in ((2, "allow-once"), (6, "reject-once")):
            self.model.active = Spec(str(key), "bash", {"command": command})
            self.model.sent, self.model.outputs, self.model.debug = 0, [], False
            params = {"content": [{"type": "text", "text": f"review {key}"}]}
            if tid:
                params["threadId"] = tid
            else:
                params.update(agentId="aster", cwd=str(self.workspace), options={"mode": "yolo"})
            reply = self.rpc(self.stream, key, "threads.send" if tid else "threads.start", params)
            if not tid:
                tid = reply["result"]["thread"]["id"]
            for _ in range(100):
                frame = desktop.read_frame(self.stream)
                self.assertNotEqual(frame.get("event"), "thread.completed")
                item = frame.get("data", {}).get("event", {}).get("item", {})
                if item.get("type") == "request":
                    break
            self.assertEqual(item["detail"], command)
            self.assertEqual(marker.exists(), previous is not None)
            resolution = {"type": "selected", "optionId": "allow-once"}
            if previous:
                stale = self.rpc(self.stream, key+1, "threads.respond", dict(threadId=tid, requestId=previous, resolution=resolution))
                self.assertIn("error", stale)
            previous = item["requestId"]
            resolution["optionId"] = decision
            approved = self.rpc(self.stream, key+2, "threads.respond", dict(threadId=tid, requestId=previous, resolution=resolution))
            self.assertIn("result", approved)
            for _ in range(100):
                if desktop.read_frame(self.stream).get("event") == "thread.completed":
                    break
            self.assertEqual(marker.read_text(), "x")

    def test_scheduled_once_dispatches_offline_and_does_not_replay(self):
        task = dict(id="", agentId="aster", cwd=str(self.workspace), title="自动提醒", prompt="Drink water",
                    model=None, repeat="once", expression="", runs=[], paused=False,
                    nextRun=int(time.time()*1000)+1300, threadId=None, failed=False)
        for seq, paused in [(2, True), (3, False), (4, False)]:
            saved = self.rpc(self.stream, seq, "tasks", {"action": "save", "task": task | {"paused": paused}})
            self.assertIn("result", saved)
            if seq == 3:
                self.rpc(self.stream, 5, "tasks", {"action": "delete", "id": saved["result"]["savedId"]})
        self.stream.close()
        deadline = time.monotonic()+8
        while time.monotonic()<deadline and not self.model.requests:
            time.sleep(0.1)
        self.assertEqual(len(self.model.requests), 1)
        self.stop_host(self.host)
        self.connect()
        time.sleep(1.2)
        paused, done = self.rpc(self.stream, 6, "tasks", {"action": "list"})["result"]["tasks"]
        self.assertEqual(paused["runs"], [])
        self.assertIsNone(done["nextRun"])
        run, = done["runs"]
        self.assertFalse(run["manual"])
        self.assertEqual(run["threadId"], done["threadId"])
        self.assertGreaterEqual(run["at"], task["nextRun"])
        self.assertEqual(len(self.model.requests), 1)

    def test_scheduled_overdue_runs_coalesce_and_legacy_tasks_stay_paused(self):
        self.stream.close()
        self.stop_host(self.host)
        file = self.root / "state" / "desktop-tasks.json"
        file.parent.mkdir(exist_ok=True)
        due = int(time.time()*1000)-185000
        task = dict(id="legacy", agentId="aster", cwd=str(self.workspace), title="Reminder", prompt="Drink water",
                    model=None, repeat="interval", expression="1", runs=[], paused=False, nextRun=due,
                    threadId=None, failed=False)
        file.write_text(json.dumps([task]), encoding="utf-8")
        self.connect()
        listed, = self.rpc(self.stream, 2, "tasks", {"action": "list"})["result"]["tasks"]
        self.assertEqual(listed, task | {"paused": True})
        self.assertEqual(self.model.requests, [])
        self.rpc(self.stream, 3, "tasks", {"action": "pause", "id": "legacy", "paused": False})
        deadline = time.monotonic()+8
        while time.monotonic()<deadline and not self.model.requests:
            time.sleep(0.1)
        self.assertEqual(len(self.model.requests), 1)
        record, = self.rpc(self.stream, 4, "tasks", {"action": "list"})["result"]["tasks"]
        self.assertEqual(record["nextRun"], due + 240000)
        self.assertEqual(len(record["runs"]), 1)
        self.assertFalse(record["runs"][0]["manual"])

    def test_scheduled_failed_launch_does_not_repeat_or_starve_other_tasks(self):
        removed = self.root / "removed"
        removed.mkdir()
        task = dict(id="", agentId="aster", cwd=str(removed), title="Reminder", prompt="Check",
                    model=None, repeat="once", expression="", runs=[], paused=False,
                    nextRun=int(time.time()*1000)+1500, threadId=None, failed=False)
        self.assertIn("result", self.rpc(self.stream, 2, "tasks", {"action": "save", "task": task}))
        removed.rmdir()
        self.assertIn("result", self.rpc(self.stream, 3, "tasks", {
            "action": "save", "task": task | {"cwd": str(self.workspace)}}))
        deadline = time.monotonic()+10
        while time.monotonic()<deadline and not self.model.requests:
            time.sleep(0.1)
        self.assertEqual(len(self.model.requests), 1)
        failed, sent = self.rpc(self.stream, 4, "tasks", {"action": "list"})["result"]["tasks"]
        self.assertTrue(failed["failed"])
        self.assertIsNone(failed["nextRun"])
        run, = failed["runs"]
        self.assertIsNone(run["threadId"])
        self.assertFalse(run["manual"])
        self.assertFalse(sent["failed"])
        self.assertTrue(sent["threadId"].startswith("aster:"))

    def test_scheduled_recurrence_and_invalid_rules(self):
        task = dict(id="", agentId="aster", cwd=str(self.workspace), title="Reminder", prompt="Drink water",
                    model=None, repeat="interval", expression="30", runs=[], paused=True, nextRun=None,
                    threadId=None, failed=False)
        for seq, (repeat, expression) in enumerate([("interval", "0"), ("cron", "60 * * * *"),
                ("cron", "*/0 * * * *"), ("cron", "0 9 31 2 *"), ("once", "")], 2):
            result = self.rpc(self.stream, seq, "tasks", {"action": "save", "task": task | {
                "repeat": repeat, "expression": expression}})
            self.assertIn("error", result)
        for seq, count in enumerate((0, -1, 1.2, "5", 525601), 21):
            result = self.rpc(self.stream, seq, "tasks", {"action": "save", "task": task | {"remainingRuns": count}})
            self.assertIn("error", result)
        before = int(time.time()*1000)
        saved = self.rpc(self.stream, 8, "tasks", {"action": "save", "task": task})["result"]
        self.assertGreaterEqual(saved["tasks"][0]["nextRun"], before+1800000)
        self.assertLessEqual(saved["tasks"][0]["nextRun"], int(time.time()*1000)+1800000)
        saved = self.rpc(self.stream, 9, "tasks", {"action": "save", "task": task | {
            "repeat": "customDays", "expression": "15 */2 * * 1-5,7"}})["result"]
        due = saved["tasks"][1]["nextRun"]
        self.assertGreater(due, before)
        local = time.localtime(due/1000)
        self.assertEqual((local.tm_hour % 2, local.tm_min, local.tm_sec), (0, 15, 0))
        self.assertNotEqual(local.tm_wday, 5)

    def test_task_run_opens_named_threads_and_retains_history(self):
        task = dict(id="", agentId="aster", cwd=str(self.workspace), title="喝水提醒", prompt="Drink water",
                    model=None, repeat="interval", expression="30", runs=[], paused=True, nextRun=None,
                    threadId=None, failed=False)
        saved = self.rpc(self.stream, 2, "tasks", {"action": "save", "task": task})["result"]
        task_id = saved["savedId"]
        self.assertIn("error", self.rpc(self.stream, 3, "tasks", {"action": "run", "id": "unknown"}))
        ids = []
        for seq in (4, 5):
            packet = self.rpc(self.stream, seq, "tasks", {"action": "run", "id": task_id})
            self.assertNotIn("error", packet)
            record, = packet["result"]["tasks"]
            self.assertTrue(record["paused"])
            tid = record["threadId"]
            self.assertTrue(tid.startswith("aster:"))
            self.assertNotIn(tid, ids)
            ids.insert(0, tid)
            self.assertEqual([r["threadId"] for r in record["runs"]], ids)
            self.assertTrue(record["runs"][0]["manual"])
            self.assertGreater(record["runs"][0]["at"], 0)
            for _ in range(100):
                event = desktop.read_frame(self.stream)
                if event.get("event") == "thread.completed":
                    thread = event["data"]["thread"]
                    self.assertEqual(thread["id"], tid)
                    self.assertEqual(thread["title"], task["title"])
                    break
            else:
                self.fail("missing task completion")
        self.assertEqual(len(self.model.requests), 2)
        self.assertEqual(self.rpc(self.stream, 6, "tasks", {"action": "list"})["result"]["tasks"], [record])

        edited = task | {"id": task_id, "title": "Updated", "expression": "60"}
        changed = self.rpc(self.stream, 7, "tasks", {"action": "save", "task": edited})
        revised_due = changed["result"]["tasks"][0]["nextRun"]
        self.assertGreater(revised_due, record["nextRun"])
        self.assertEqual(changed["result"]["tasks"], [record | {"title": "Updated", "expression": "60", "nextRun": revised_due}])
        self.assertIn("result", self.rpc(self.stream, 8, "projects.add", {"path": str(self.workspace)}))
        self.stream.close()
        self.stop_host(self.host)
        self.connect()
        listed = self.rpc(self.stream, 2, "tasks", {"action": "list"})["result"]["tasks"]
        self.assertEqual(listed, changed["result"]["tasks"])
        latest = self.rpc(self.stream, 3, "threads.open", {"threadId": listed[0]["threadId"]})
        self.assertEqual(latest["result"]["thread"]["title"], task["title"])

    def test_scheduled_draft_can_be_paused_and_deleted_by_id(self):
        task = dict(id="", agentId="aster", cwd=str(self.workspace), title="Reminder", prompt="Drink water",
                    model=None, repeat="interval", expression="30", runs=[], paused=False, nextRun=None,
                    threadId=None, failed=False, draftSource=["aster:thread", "call-1"])
        saved = self.rpc(self.stream, 2, "tasks", {"action": "save", "task": task})["result"]
        task_id = saved["savedId"]
        self.assertTrue(task_id)
        due = saved["tasks"][0]["nextRun"]
        self.assertGreater(due, int(time.time()*1000))
        self.assertEqual(saved["tasks"], [task | {"id": task_id, "nextRun": due}])
        tid = self.send(7, "帮我删除定时任务 Reminder")
        request, = self.model.requests
        draft, = [t["function"] for t in request["tools"] if t["function"]["name"] == "draft_scheduled_task"]
        self.assertIn("choose Pause or Delete", draft["description"])
        self.assertIn("Never instruct a scheduled run to delete itself", draft["description"])
        items = self.rpc(self.stream, 8, "threads.items", {"threadId": tid})["result"]["items"]
        self.assertFalse(any(i["type"] == "notice" and i["level"] == "error" for i in items))
        self.assertEqual([item["stopReason"] for item in items if item["type"] == "turn_end"], ["end_turn"])
        from history_contracts import facts_path
        facts = facts_path(self.workspace, tid.split(":", 1)[1]).read_bytes().splitlines()
        self.assertIn("turn.complete", [json.loads(line)["type"] for line in facts])
        self.assertFalse(any(b"run.tool_refusal_cycle" in line for line in facts))
        self.assertEqual(self.rpc(self.stream, 9, "tasks", {"action": "list"})["result"], saved | {"savedId": None})
        paused = self.rpc(self.stream, 3, "tasks", {"action": "pause", "id": task_id, "paused": True})
        self.assertTrue(paused["result"]["tasks"][0]["paused"])
        self.assertIn("error", self.rpc(self.stream, 4, "tasks", {"action": "delete", "id": "missing"}))
        deleted = self.rpc(self.stream, 5, "tasks", {"action": "delete", "id": task_id})
        self.assertEqual(deleted["result"]["tasks"], [])
        self.assertEqual(self.rpc(self.stream, 6, "tasks", {"action": "list"})["result"]["tasks"], [])

    def test_codex_one_time_selection_resumes_and_sends_once(self):
        desktop.write_rollout(self.root, self.workspace)
        old = self.root / "older"
        new = self.root / "新版 Codex"
        old.mkdir()
        new.mkdir()
        first = desktop.fixture(old / "codex", compatible=True, pagination=False)
        second = desktop.fixture(new / "codex", compatible=True)
        self.env.update(PATH=os.pathsep.join([str(old), str(new)]), CODEX_HOME=str(self.root / ".codex"))
        self.connect()
        pin = {"agents": {"codex": {"enabled": True, "binaryPath": str(first)}}}
        self.assertIn("result", self.rpc(self.stream, 2, "settings.update", {"patch": pin}))
        draft = "继续之前的会话 🌲"
        reply = self.rpc(self.stream, 3, "threads.send", {
            "threadId": "codex:" + desktop.SESSION, "codexCandidate": str(second),
            "content": [{"type": "text", "text": draft}],
        })
        self.assertIn("result", reply)
        log = self.root / "probe.log"
        deadline = time.monotonic() + 5
        while True:
            rows = [json.loads(line) for line in log.read_text(encoding="utf-8").splitlines()]
            if any(row["method"] == "turn/start" for row in rows) or time.monotonic() >= deadline:
                break
            time.sleep(0.02)
        resumed, = [row["params"] for row in rows if row["method"] == "thread/resume"]
        sent, = [row["params"] for row in rows if row["method"] == "turn/start"]
        self.assertEqual(resumed["threadId"], desktop.SESSION)
        self.assertEqual(sent["threadId"], desktop.SESSION)
        self.assertEqual(sent["input"][0]["text"], draft)
        settings = self.rpc(self.stream, 4, "settings.get", {})["result"]
        self.assertEqual(settings["agents"]["codex"]["binaryPath"], str(first))

    def test_codex_binary_pin_and_reset(self):
        binary = desktop.fixture(self.root / "Codex 独立", compatible=True)
        def save(seq, **fields):
            return self.rpc(self.stream, seq, "settings.update", {"patch": {"agents": {"codex": fields}}})
        self.assertIn("error", save(2, binaryPath="relative/codex"))
        self.assertIn("error", save(3, binaryPath=str(binary), env={"TOKEN": "must-not-persist"}))
        self.assertEqual(save(4, binaryPath=str(binary))["result"]["agents"]["codex"]["binaryPath"], str(binary))
        self.assertEqual(save(5, enabled=True)["result"]["agents"]["codex"]["binaryPath"], str(binary))
        self.stream.close()
        self.stop_host(self.host)
        self.connect()
        agents = self.rpc(self.stream, 2, "agents.refresh", {})["result"]["agents"]
        self.assertEqual(next(a["path"] for a in agents if a["id"] == "codex"), str(binary))
        result = self.rpc(self.stream, 3, "agents.probe", {
            "agentId": "codex", "sessionId": "fixture", "cwd": str(self.workspace),
        })["result"]
        self.assertEqual(result["candidatePaths"], [str(binary)])
        self.assertEqual(result["capability"], "compatible")
        binary.unlink()
        agents = self.rpc(self.stream, 4, "agents.refresh", {})["result"]["agents"]
        self.assertFalse(next(a["installed"] for a in agents if a["id"] == "codex"))
        self.assertIsNone(save(5, binaryPath=None)["result"]["agents"]["codex"]["binaryPath"])
        self.assertNotIn("must-not-persist", (self.root / "state/desktop-settings.jsonl").read_text(encoding="utf-8"))

    @unittest.skipIf(os.name == "nt", "POSIX exec and process liveness")
    def test_account_revocation_reloads_existing_session(self):
        self.check_revocation(custom=False)

    @unittest.skipIf(os.name == "nt", "POSIX exec and process liveness")
    def test_custom_storage_keeps_host_account_policy(self):
        self.check_revocation(custom=True)

    @unittest.skipIf(os.name == "nt", "POSIX exec and process liveness")
    def test_import_revocation_during_prompt_allows_turn_to_finish(self):
        self.check_revocation(custom=False, inflight=True)

    @unittest.skipIf(os.name == "nt", "POSIX exec and process liveness")
    def test_client_access_revoke_next_turn(self):
        self.check_revocation(custom=False, granular=True)

    def check_revocation(self, custom, inflight=False, granular=False):
        self.stream.close()
        self.stop_host(self.host)
        real = self.env["ASTER_ACP_BIN"]
        wrapper = self.root / "observe-launch"
        log = self.root / "launches"
        wrapper.write_text(
            f"#!{sys.executable}\n"
            "import sys, os, json\n"
            f"with open({str(log)!r}, 'a', encoding='utf-8') as out:\n"
            "    out.write(json.dumps([os.getpid(), '--import-accounts' in sys.argv, "
            "'--strict-isolation' in sys.argv, os.environ['ASTER_HOME']]) + '\\n')\n"
            f"os.execv({real!r}, [{real!r}, *sys.argv[1:]])\n", encoding="utf-8")
        wrapper.chmod(0o700)
        self.env["ASTER_ACP_BIN"] = str(wrapper)
        self.connect()
        quick = self.root / ("快速 会话" if custom else "state")
        if custom:
            params = {"kind": "quick_chats", "path": str(quick)}
            self.assertIn("result", self.rpc(self.stream, 2, "storage.set", params))
        patch = {"agents": {"aster": {"extraArgs": ["--import-accounts", "codex"]}}}
        if granular:
            patch = {"clientAccess": {"codex": dict(credentials=True, history=False, skills=False, agent=False)}}
        self.assertIn("result", self.rpc(self.stream, 3, "settings.update", {"patch": patch}))
        def revoke():
            if granular:
                patch["clientAccess"]["codex"]["credentials"] = False
            response = self.rpc(self.stream, 5, "settings.update", {"patch": patch if granular else {"strictIsolation": True}})
            self.assertIn("result", response)

        if inflight:
            started = threading.Event()
            allow = threading.Event()

            class Delayed(replay.Model):
                def do_POST(self):
                    started.set()
                    if allow.wait(10):
                        super().do_POST()

            self.model.RequestHandlerClass = Delayed

            def change_settings():
                try:
                    self.assertTrue(started.wait(5))
                    revoke()
                finally:
                    allow.set()

            tid = self.send(4, "first", after_start=change_settings)
        else:
            tid = self.send(4, "first")
            revoke()

        def launches():
            return [json.loads(line) for line in log.read_text(encoding="utf-8").splitlines()]
        prior = [pid for pid, imported, _, _ in launches() if imported]
        self.assertTrue(prior)
        self.assertTrue(any(record[1:] == [True, False, str(quick)] for record in launches()), launches())
        for pid in prior:
            end = time.monotonic() + 3
            while True:
                try:
                    os.kill(pid, 0)
                except ProcessLookupError:
                    break
                if time.monotonic() >= end:
                    self.fail("ACP with revoked import permissions remained live")
                time.sleep(0.02)
        self.send(6, "second", tid)
        self.assertEqual([msg["content"] for msg in self.model.requests[-1]["messages"]
                          if msg["role"] == "user"], ["first", "second"])
        self.assertEqual(launches()[-1][1:], [False, not granular, str(quick)])

    def test_client_access_corrupt_record_denies_integration(self):
        state = self.root / "state" / "desktop-settings.jsonl"
        state.write_text('{"launchSettingsV1":true,"clientAccessV1":true,"params":', encoding="utf-8")
        packet = self.rpc(self.stream, 2, "agents.probe", {
            "agentId": "codex", "sessionId": None, "enumerateCandidates": True})
        self.assertEqual(packet.get("error", {}).get("code"), "forbidden")

    def test_client_access_independent_grants_and_revocation(self):
        home = self.codex_home()
        (home / "models_cache.json").write_text(json.dumps({"models": [{"slug": "visible"}]}), encoding="utf-8")
        from test_desktop_sources import CLAUDE_ID, CODEX_ID, write_external_history
        write_external_history(self.root, self.root)
        self.env["HOME"] = str(self.root)
        self.env["ASTER_CODEX_BIN"] = str(desktop.fixture(self.root / "codex", compatible=True))
        skill = self.root / ".codex" / "skills" / "example" / "SKILL.md"
        skill.parent.mkdir(parents=True)
        skill.write_text("---\nname: example\ndescription: FixtureSkillAccessOnly\n---\nHello", encoding="utf-8")
        self.connect()
        tid = "codex:" + CODEX_ID

        def grant(seq, **allowed):
            access = dict(credentials=False, history=False, skills=False, agent=False)
            access.update(allowed)
            packet = self.rpc(self.stream, seq, "settings.update", {"patch": {"clientAccess": {"codex": access}}})
            self.assertEqual(packet["result"]["clientAccess"]["codex"], access)

        def check(seq, credentials, history, skills):
            options = self.rpc(self.stream, seq, "agents.options", {"agentId": "aster", "cwd": str(self.workspace)})
            self.assertEqual("codex/visible" in json.dumps(options["result"]), credentials)
            threads = self.rpc(self.stream, seq + 1, "threads.list", {})["result"]["threads"]
            self.assertIn("claude:" + CLAUDE_ID, {t["id"] for t in threads})
            self.assertEqual(tid in {t["id"] for t in threads}, history)
            opened = self.rpc(self.stream, seq + 2, "threads.open", {"threadId": tid})
            self.assertEqual("result" in opened, history)
            if not history:
                self.assertEqual(opened["error"]["code"], "forbidden")
            targets = self.rpc(self.stream, seq + 3, "skills", {})["result"]["targets"]
            self.assertEqual("example" in {t["name"] for t in targets}, skills)

        grant(2, skills=True)
        check(3, False, False, True)
        original = self.send(38, "first")
        self.assertIn("FixtureSkillAccessOnly", json.dumps(self.model.requests[-1]))
        self.assertEqual(self.rpc(self.stream, 7, "agents.probe", {
            "agentId": "codex", "sessionId": desktop.SESSION})["error"]["code"], "forbidden")
        grant(8, history=True)
        check(9, False, True, False)
        self.send(39, "second", original)
        self.assertNotIn("FixtureSkillAccessOnly", json.dumps(self.model.requests[-1]))
        grant(13, credentials=True)
        check(14, True, False, False)
        grant(18, agent=True)
        check(19, False, False, False)
        allowed = self.rpc(self.stream, 33, "agents.probe", {
            "agentId": "codex", "sessionId": None, "enumerateCandidates": True})
        self.assertIn("result", allowed)
        for key, patch in enumerate([{"codex": {"agent": True}}, {"unknown": {}},
                                     {"codex": {"credentials": 1, "history": False, "skills": True, "agent": False}}], 23):
            self.assertIn("error", self.rpc(self.stream, key, "settings.update", {"patch": {"clientAccess": patch}}))
        grant(26)
        self.stream.close()
        self.stop_host(self.host)
        self.connect()
        check(27, False, False, False)
        self.assertEqual(self.rpc(self.stream, 34, "agents.probe", {
            "agentId": "codex", "sessionId": None, "enumerateCandidates": True})["error"]["code"], "forbidden")
        self.assertNotIn("synthetic", (self.root / "state" / "desktop-settings.jsonl").read_text(encoding="utf-8"))

    def test_account_switches_drive_catalog(self):
        home = self.codex_home(imported=False)
        (home / "models_cache.json").write_text(json.dumps({"models": [{"slug": "visible"}]}), encoding="utf-8")
        self.connect()
        def models(seq):
            response = self.rpc(self.stream, seq, "agents.options", {"agentId": "aster", "cwd": str(self.workspace)})
            option = next(o for o in response["result"]["options"] if o["id"] == "model")
            return {item["value"] for item in option["choices"]}
        def args(seq, flags):
            return self.rpc(self.stream, seq, "settings.update", {"patch": {"agents": {"aster": {"extraArgs": flags}}}})
        self.assertEqual(models(2), {"mock/gpt"})
        flags = ["--import-accounts", "codex"]
        self.assertEqual(args(3, flags)["result"]["agents"]["aster"]["extraArgs"], flags)
        self.assertEqual(models(4), {"mock/gpt", "codex/visible"})
        self.assertIn("error", args(5, flags + ["--deny-account-imports"]))
        self.assertIn("error", args(6, ["--import-accounts", "unknown"]))
        self.assertEqual(models(7), {"mock/gpt", "codex/visible"})
        args(8, ["--deny-account-imports"])
        self.assertEqual(models(9), {"mock/gpt"})
        self.assertIn("result", args(10, flags))
        self.rpc(self.stream, 11, "settings.update", {"patch": {"strictIsolation": True}})
        self.assertEqual(models(12), {"mock/gpt"})
        self.send(13, "isolated")

    @unittest.skipIf(os.name == "nt", "POSIX executable with a shebang")
    def test_codebuddy_saved_executable_and_dependency_path(self):
        self.check_codebuddy(saved=True)

    @unittest.skipIf(os.name == "nt", "POSIX executable with a shebang")
    def test_codebuddy_explicit_path_and_acp_handshake(self):
        self.check_codebuddy(saved=False)

    @unittest.skipIf(os.name == "nt", "POSIX executable with a shebang")
    def test_codebuddy_refresh_checks_initialize_and_preserves_explicit_path(self):
        self.stream.close()
        self.stop_host(self.host)
        self.env.pop("ASTER_CODEBUDDY_BIN", None)
        log = self.root / "probes"
        candidates = []
        for directory, version in (("broken", 0), ("unsupported", 2), ("独立 CLI", 1)):
            binary = self.root / directory / "codebuddy"
            binary.parent.mkdir()
            binary.write_text(
                f"#!{sys.executable}\n"
                "import json, sys\n"
                "packet = json.loads(sys.stdin.readline())\n"
                f"with open({str(log)!r}, 'a', encoding='utf-8') as f:\n"
                f"    print({version}, packet['method'], *sys.argv[1:], file=f)\n"
                f"if not {version}: sys.exit(0)\n"
                f"result = dict(protocolVersion={version}, agentInfo=dict(name='fixture', version='2.181.0'))\n"
                "print(json.dumps(dict(jsonrpc='2.0', id=packet['id'], result=result)), flush=True)\n"
                "line = sys.stdin.readline()\n"
                "if line:\n"
                f"    with open({str(log)!r}, 'a', encoding='utf-8') as f:\n"
                "        print(json.loads(line)['method'], file=f)\n",
                encoding="utf-8")
            binary.chmod(0o700)
            candidates.append(binary)
        self.env["PATH"] = os.pathsep.join(str(p.parent) for p in candidates)
        self.connect()

        def buddy(seq, method):
            result = self.rpc(self.stream, seq, method, {})["result"]["agents"]
            return next(a for a in result if a["id"] == "codebuddy")

        self.assertEqual(buddy(1, "agents.list")["path"], str(candidates[0]))
        self.assertFalse(log.exists())
        found = buddy(2, "agents.refresh")
        self.assertEqual(found["path"], str(candidates[2]))
        self.assertEqual(found["version"], "2.181.0")
        self.assertTrue(found["installed"])
        self.assertIsNone(found["error"])
        expected = [f"{i} initialize --acp" for i in (0, 2, 1)]
        self.assertEqual(log.read_text(encoding="utf-8").splitlines(), expected)
        self.assertEqual(buddy(3, "agents.list")["path"], str(candidates[2]))
        self.assertEqual(log.read_text(encoding="utf-8").splitlines(), expected)
        patch = {"agents": {"codebuddy": {"binaryPath": str(candidates[0])}}}
        self.assertIn("result", self.rpc(self.stream, 4, "settings.update", {"patch": patch}))
        broken = buddy(5, "agents.refresh")
        self.assertEqual(broken["path"], str(candidates[0]))
        self.assertIn("initialize", broken["error"])
        self.assertEqual(log.read_text(encoding="utf-8").splitlines(), expected + [expected[0]])
        candidates[0].write_text("#!/usr/bin/env node\n", encoding="utf-8")
        patch["agents"]["codebuddy"]["env"] = {"PATH": str(self.workspace)}
        self.assertIn("result", self.rpc(self.stream, 6, "settings.update", {"patch": patch}))
        self.assertIn("Node.js not found", buddy(7, "agents.refresh")["error"])

    @unittest.skipIf(os.name == "nt", "POSIX executable with a shebang")
    def test_codebuddy_session_skips_nonresponsive_cli_before_sending_prompt(self):
        self.check_codebuddy(saved=False, fallback=True)

    def check_codebuddy(self, saved, fallback=False):
        self.stream.close()
        self.stop_host(self.host)
        binary = self.root / "CodeBuddy 独立"
        marker = self.root / "initialized"
        node = self.root / ("自定义" if saved else ".local") / "bin" / "node"
        node.parent.mkdir(parents=True, exist_ok=True)
        node.write_text(f'#!/bin/sh\nexec {shlex.quote(sys.executable)} "$@"\n', encoding="utf-8")
        node.chmod(0o700)
        self.env["PATH"] = str(self.workspace)
        binary.write_text(
            "#!/usr/bin/env node\n"
            "import json, pathlib, sys\n"
            "req = json.loads(sys.stdin.readline())\n"
            f"pathlib.Path({str(marker)!r}).write_text(json.dumps([sys.argv[1:], req['method']]))\n"
            "print(json.dumps({'jsonrpc':'2.0','id':req['id'],'result':{'protocolVersion':1}}), flush=True)\n"
            "sys.stdin.readline()\n",
            encoding="utf-8",
        )
        binary.chmod(0o700)
        if fallback:
            self.env.pop("ASTER_CODEBUDDY_BIN", None)
            broken = self.workspace / "codebuddy"
            broken.write_text("#!/bin/sh\nread -r request\nexit 0\n", encoding="utf-8")
            broken.chmod(0o700)
            binary = binary.rename(node.parent / "codebuddy")
        elif not saved:
            self.env["ASTER_CODEBUDDY_BIN"] = str(binary)
        self.connect()
        if saved:
            patch = {"agents": {"codebuddy": {"binaryPath": str(binary), "env": {"PATH": str(node.parent)}}}}
            result = self.rpc(self.stream, 10, "settings.update", {"patch": patch})
            self.assertEqual(result["result"]["agents"]["codebuddy"]["env"], {"PATH": str(node.parent)})
        agents = self.rpc(self.stream, 2, "agents.list", {})["result"]["agents"]
        buddy = next(a for a in agents if a["id"] == "codebuddy")
        self.assertEqual(buddy["path"], str(broken if fallback else binary))
        self.assertEqual(buddy["auth"]["state"], "unknown")
        self.rpc(self.stream, 3, "threads.start", {
            "agentId": "codebuddy", "cwd": str(self.workspace),
            "content": [{"type": "text", "text": "hello"}], "options": {},
        })
        for _ in range(20):
            if marker.exists():
                break
            desktop.read_frame(self.stream)
        self.assertEqual(json.loads(marker.read_text(encoding="utf-8")), [["--acp"], "initialize"])

    @unittest.skipIf(os.name == "nt", "POSIX shell deletion syntax")
    def connector_peer(self):
        peer = self.root / "本地 MCP.py"
        peer.write_text("""import json, sys
from pathlib import Path
for line in sys.stdin:
    request = json.loads(line)
    if "id" not in request:
        continue
    method = request["method"]
    with Path(__file__).with_suffix(".calls").open("a") as log:
        print(method, file=log)
    if method == "initialize":
        result = {"protocolVersion":"2025-03-26","capabilities":{"tools":{}},
                  "serverInfo":{"name":"lab","version":"1"}}
    elif method == "tools/list":
        result = {"tools":[{"name":"probe","inputSchema":{"type":"object"}}]}
    else:
        assert method == "tools/call"
        result = {"content":[{"type":"text","text":"connector-reply"}]}
    print(json.dumps({"jsonrpc":"2.0","id":request["id"],"result":result}), flush=True)
""", encoding="utf-8")
        return peer

    def test_workspace_connector_consent_tracks_exact_declaration(self):
        peer = self.connector_peer()
        config = self.workspace / ".aster" / "config.acl"
        config.parent.mkdir(exist_ok=True)
        config.write_text('mcp_servers "lab" {\n transport = "stdio"\n command = ' + json.dumps(sys.executable)
                          + '\n args = [' + json.dumps(str(peer)) + ']\n}\n', encoding="utf-8")
        def catalogue(key, trust=None):
            return self.rpc(self.stream, key, "connectors", {"cwd":str(self.workspace), "trust":trust})
        # An explicit config suppresses untrusted repository layers.
        self.assertEqual(catalogue(2)["result"]["connectors"], [])
        self.stream.close()
        self.stop_host(self.host)
        home = self.root / ".aster"
        home.mkdir(exist_ok=True)
        (home / "config.acl").write_bytes(Path(self.env["ASTER_CONFIG"]).read_bytes())
        self.env["ASTER_CONFIG"] = ""
        self.connect()
        item, = catalogue(2)["result"]["connectors"]
        self.assertFalse(item["trusted"])
        self.assertEqual(item["name"], "lab")
        self.assertNotIn(str(peer), json.dumps(item))
        self.assertIn("error", catalogue(3, "all"))
        self.assertTrue(catalogue(4, item["id"])["result"]["connectors"][0]["trusted"])
        config.write_text(config.read_text(encoding="utf-8").replace("MCP.py", "changed.py"), encoding="utf-8")
        self.assertIn("error", catalogue(5, item["id"]))
        changed, = catalogue(6)["result"]["connectors"]
        self.assertFalse(changed["trusted"])
        self.assertNotEqual(changed["id"], item["id"])
        self.assertFalse(peer.with_suffix(".calls").exists())

    def test_market_connector_is_scoped_to_explicit_aster_start(self):
        peer = self.connector_peer()
        item = dict(kind="connector", id="local/lab", name="lab", description="", installed=False,
                    runtimeName=None, logoUrl=None, command=sys.executable, args=[str(peer)], endpoint=None)
        def market(key, **params):
            return self.rpc(self.stream, key, "market", params)
        self.assertIn("error", market(2, action="install", item=item | {"args":[1]}))
        saved = market(3, action="install", item=item, upload=None)["result"]
        self.assertEqual(saved["total"], 1)
        installed, = saved["items"]
        self.assertTrue(installed["installed"])
        self.assertEqual(market(4, action="installed", kind="connector")["result"], saved)
        self.send(5, "ordinary")
        self.assertFalse(peer.with_suffix(".calls").exists())
        self.assertNotIn("mcp__lab__probe", json.dumps(self.model.requests))
        params = dict(agentId="aster", cwd=str(self.workspace), options={"connector": installed["id"]},
                      content=[{"type":"text","text":"check selected connector"}])
        self.assertIn("error", self.rpc(self.stream, 6, "threads.start", params | {"agentId":"codex"}))
        self.assertFalse(peer.with_suffix(".calls").exists())
        self.model.RequestHandlerClass = Playback
        self.model.active = Spec("probe", "mcp__lab__probe", {})
        self.model.sent, self.model.outputs, self.model.debug = 0, [], False
        self.assertIn("result", self.rpc(self.stream, 7, "threads.start", params))
        for _ in range(100):
            if desktop.read_frame(self.stream).get("event") == "thread.completed":
                break
        self.assertTrue(self.model.available)
        self.assertIn("connector-reply", "".join(self.model.outputs))
        self.assertIn("tools/call", peer.with_suffix(".calls").read_text())
        self.assertEqual(market(8, action="remove", kind="connector", id=installed["id"])["result"]["items"], [])
        self.assertIn("error", self.rpc(self.stream, 9, "threads.start", params))

    def test_market_connector_start_failure_is_visible_before_inference(self):
        item = dict(kind="connector", id="local/offline", name="offline",
                    command="missing-aster-mcp-fixture", args=[], endpoint=None)
        saved = self.rpc(self.stream, 2, "market", {"action":"install", "item":item})
        params = dict(agentId="aster", cwd=str(self.workspace), content=[{"type":"text","text":"probe"}],
                      options={"connector": saved["result"]["items"][0]["id"]})
        started = self.rpc(self.stream, 3, "threads.start", params)
        tid = started["result"]["thread"]["id"]
        for _ in range(100):
            if desktop.read_frame(self.stream).get("event") == "thread.completed":
                break
        items = self.rpc(self.stream, 4, "threads.items", {"threadId":tid})["result"]["items"]
        notices = [i["text"] for i in items if i["type"] == "notice" and i["level"] == "error"]
        self.assertTrue(any("offline" in t and "mcp_spawn_failed" in t and "PATH" in t for t in notices), notices)
        self.assertFalse(self.model.requests)


    def codex_home(self, imported=True):
        self.stream.close()
        self.stop_host(self.host)
        home = self.root / "codex-home"
        home.mkdir(exist_ok=True)
        self.env.update(ASTERX_HOME=str(home), CODEX_HOME=str(home), ASTER_DISABLE_CODEX_ACCOUNT="0")
        with Path(self.env["ASTER_CONFIG"]).open("a", encoding="utf-8") as config:
            if imported:
                config.write('import_accounts = ["codex"]\n')
        payload = base64.urlsafe_b64encode(b'{"exp":4102444800}').decode().rstrip("=")
        (home / "auth.json").write_text(json.dumps({"tokens": {
            "account_id": "fixture", "access_token": f"fixture.{payload}.synthetic",
        }}), encoding="utf-8")
        return home

    def test_provider_reload_refreshes_cursor_without_editing_acl(self):
        self.stream.close()
        self.stop_host(self.host)
        directory = self.root / "Cursor 目录"
        directory.mkdir()
        token, models = directory / "token", directory / "models"
        self.env.update(ASTER_DISABLE_CURSOR_ACCOUNT="0", ASTER_CURSOR_HOME=str(directory),
                        ASTER_CURSOR_TOKEN_FILE=str(token), ASTER_CURSOR_MODELS_FILE=str(models))
        self.connect()
        params = {"patch": {"agents": {"aster": {"extraArgs": ["--import-accounts", "cursor"]}}}}
        self.assertIn("result", self.rpc(self.stream, 2, "settings.update", params))
        path = Path(self.env["ASTER_CONFIG"])
        before = path.read_bytes()

        def options(seq):
            result = self.rpc(self.stream, seq, "agents.options", {"agentId": "aster"})["result"]
            self.assertNotIn("dummy-cursor-sentinel", json.dumps(result))
            return next(o for o in result["options"] if o["id"] == "model")

        self.assertIn("Sign in", options(3)["description"])
        (directory / "cli-config.json").write_text('{"authInfo":{"email":"dummy@example.invalid"}}', encoding="utf-8")
        token.write_text("dummy-cursor-sentinel", encoding="utf-8")
        self.assertIn("result", self.rpc(self.stream, 4, "providers.file", {"action": "reload"}))
        self.assertIn("Could not load", options(5)["description"])
        models.write_text("Available models\n\nsample - Sample\n", encoding="utf-8")
        self.assertIn("result", self.rpc(self.stream, 6, "providers.file", {"action": "reload"}))
        self.assertIn("cursor/sample", [c["value"] for c in options(7)["choices"]])
        self.assertIn("error", self.rpc(self.stream, 8, "providers.file", {"action": "reload", "provider": "mock"}))
        self.assertEqual(path.read_bytes(), before)

    def test_model_version_setting_and_diagnostics(self):
        home = self.codex_home()
        self.connect()
        def model(seq):
            response = self.rpc(self.stream, seq, "agents.options", {"agentId": "aster", "cwd": str(self.workspace)})
            return next(item for item in response["result"]["options"] if item["id"] == "model")
        def pin(seq, version):
            env = {"ASTER_CODEX_MODEL_VERSION": version} if version else {}
            return self.rpc(self.stream, seq, "settings.update", {"patch": {"agents": {"aster": {"env": env}}}})
        self.assertIn("model list", model(2)["description"])
        cache = home / "models_cache.json"
        for seq, version in enumerate(("0.144.5", "0.180.0-alpha.5.1"), 3):
            cache.write_text(json.dumps({"client_version": version, "models": [{"slug": "m" + str(seq)}]}),
                             encoding="utf-8")
            self.assertIn("codex/m" + str(seq), [c["value"] for c in model(seq)["choices"]])
        self.assertIn("error", pin(5, "invalid"))
        self.assertIn("result", pin(6, "0.144.5"))
        self.assertEqual([c["value"] for c in model(7)["choices"]], ["mock/gpt", "codex/m3"])
        self.assertIn("result", pin(8, "0.100.0"))
        self.assertIn("pinned", model(9)["description"])
        self.assertIn("result", pin(10, ""))
        self.assertIn("codex/m4", [c["value"] for c in model(11)["choices"]])
        (home / "auth.json").unlink()
        self.assertIn("Sign in", model(12)["description"])

    def test_codex_catalog_survives_older_client_refresh(self):
        home = self.codex_home()
        cache = home / "models_cache.json"
        new, old = "0.180.0-alpha.5.1", "0.144.5"

        def refresh(version, count):
            models = [{"slug": f"model-{i}", "private": "never-copy"} for i in range(count)]
            models.append({"slug": "hidden", "hidden": True})
            raw = json.dumps({"client_version": version, "models": models})
            cache.write_text(raw, encoding="utf-8")
            self.connect()
            reply = self.rpc(self.stream, 2, "agents.options", {"agentId": "aster", "cwd": str(self.workspace)})
            option = next(item for item in reply["result"]["options"] if item["id"] == "model")
            self.stream.close()
            self.stop_host(self.host)
            self.assertEqual(cache.read_text(encoding="utf-8"), raw)
            return {item["value"] for item in option["choices"] if item["value"].startswith("codex/")}

        full = {f"codex/model-{i}" for i in range(9)}
        self.assertEqual(refresh(new, 9), full)
        self.assertEqual(refresh(old, 1), full)
        self.assertEqual(refresh(new, 9), full)
        self.env["ASTER_CODEX_MODEL_VERSION"] = new
        self.assertEqual(refresh(old, 1), full)
        self.env["ASTER_CODEX_MODEL_VERSION"] = old
        self.assertEqual(refresh(new, 9), {"codex/model-0"})
        del self.env["ASTER_CODEX_MODEL_VERSION"]
        self.assertEqual(refresh(new, 2), {"codex/model-0", "codex/model-1"})
        login = home / "auth.json"
        auth = json.loads(login.read_text(encoding="utf-8"))
        auth["tokens"]["account_id"] = "second-account"
        login.write_text(json.dumps(auth), encoding="utf-8")
        self.assertEqual(refresh(old, 1), {"codex/model-0"})
        files = list((self.root / "state" / "codex-models").glob("*.json"))
        self.assertEqual(len(files), 3)
        for file in files:
            self.assertNotRegex(file.read_text(encoding="utf-8"), "synthetic|fixture|never-copy|second-account|hidden")

    def test_isolation_removes_imported_models_from_catalog(self):
        home = self.codex_home()
        (home / "models_cache.json").write_text(json.dumps({
            "models": [{"slug": "demo", "visibility": "list", "supported_in_api": True}],
        }), encoding="utf-8")
        self.connect()

        def choices(seq):
            reply = self.rpc(self.stream, seq, "agents.options", {"agentId": "aster", "cwd": str(self.workspace)})
            self.assertNotIn("synthetic", json.dumps(reply))
            option = next(item for item in reply["result"]["options"] if item["id"] == "model")
            return {item["value"] for item in option["choices"]}

        self.assertIn("codex/demo", choices(2))
        enabled = self.rpc(self.stream, 3, "settings.update", {"patch": {"strictIsolation": True}})
        self.assertTrue(enabled["result"]["strictIsolation"])
        self.assertEqual(choices(4), {"mock/gpt"})
        self.stream.close()
        self.stop_host(self.host)
        self.connect()
        self.assertEqual(choices(5), {"mock/gpt"})
