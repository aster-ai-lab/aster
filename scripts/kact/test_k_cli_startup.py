"""Inspect real K CLI launches, model requests and local session persistence."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest
import uuid

import replay
from toolchain import EXE


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires the K pair")
class Startup(unittest.TestCase):
    def setUp(self):
        self.binary = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True) / ("aster" + EXE)
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="Aster 启动 "))).resolve()
        self.cwd = self.home / "work 项目"
        self.cwd.mkdir()
        self.model = self.enterContext(replay.ThreadingHTTPServer(("127.0.0.1", 0), replay.Model))
        self.model.requests = []
        thread = threading.Thread(target=self.model.serve_forever)
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(self.model.shutdown)
        self.env = replay.test_environment(self.home, self.model.server_port)

    def cli(self, *args, status=0):
        result = subprocess.run([self.binary, "--no-auto-update", *args], cwd=self.cwd, env=self.env,
                                stdin=subprocess.DEVNULL, capture_output=True, timeout=60)
        self.assertEqual(result.returncode, status, (args, result.stdout[:250], result.stderr[:250]))
        return result

    def catalog(self, *args):
        self.model.requests.clear()
        self.cli(*args, "-p", "Show available tools")
        [request] = [r for r in self.model.requests if r.get("stream")]
        return {tool["function"]["name"]: tool["function"] for tool in request.get("tools", [])}

    def test_disable_web_search_is_scoped_to_one_launch(self):
        def tools(*args):
            return set(self.catalog(*args))

        enabled = tools()
        self.assertTrue({"web_search", "web_fetch", "download"} <= enabled, enabled)
        self.assertEqual(tools("--disable-web-search"), enabled - {"web_search", "web_fetch"})
        self.assertEqual(tools(), enabled)
        self.cli("--disable-web-search", "--disable-web-search", "-p", "duplicate", status=2)

    def test_tool_filters_apply_to_the_current_launch_only(self):
        offered = set(self.catalog())
        self.assertTrue({"task", "ask_user", "ask_user_form", "read", "write", "ls", "search"} <= offered)
        self.assertEqual(set(self.catalog("--tools", "read_file, grep,list_dir")), {"read", "search", "ls"})
        self.assertEqual(set(self.catalog("--tools=read,web_search,write", "--disallowed-tools=write",
                                          "--disable-web-search")), {"read"})
        self.assertEqual(set(self.catalog("--no-ask-user", "--no-subagents")),
                         offered - {"task", "ask_user", "ask_user_form"})
        self.assertEqual(set(self.catalog("--disallowed-tools", "Agent,run_terminal_cmd,search_replace")),
                         offered - {"task", "bash", "background", "edit"})
        self.assertEqual(set(self.catalog()), offered)

    def test_selected_workers_are_filtered_before_delegation(self):
        catalog = self.catalog("--disallowed-tools", "write,Agent(explore, plan),web_search")
        self.assertNotIn("write", catalog)
        self.assertNotIn("web_search", catalog)
        tasks = catalog["task"]["parameters"]["properties"]["tasks"]
        self.assertEqual(tasks["items"]["properties"]["agent"]["enum"], ["general", "review", "verification"])
        self.assertNotIn("task", self.catalog("--disallowed-tools", "Agent(general,explore,plan,review,verification)"))

    def test_interactive_launch_warns_when_given_headless_tool_lists(self):
        result = self.cli("--tools", "read", "--disallowed-tools", "write")
        self.assertIn(b"--tools only applies to headless mode", result.stderr)
        self.assertIn(b"--disallowed-tools only applies to headless mode", result.stderr)
        self.assertFalse(self.model.requests)

    def test_max_turns_is_positive_bounded_and_headless_only(self):
        for value in ("", "0", "-1", "+1", "1s", "1.0", "4294967296"):
            with self.subTest(value=value):
                self.cli("--max-turns=" + value, "-p", "not reached", status=2)
        self.cli("--max-turns", "1", "--max-turns", "2", "-p", "not reached", status=2)
        self.assertIn(b"--max-turns", self.cli("--max-turns=1").stderr)
        self.assertFalse(self.model.requests)
        self.cli("--max-turns", "1", "-p", "one direct response")
        self.assertEqual(len([req for req in self.model.requests if req.get("stream")]), 1)

    def test_structured_result_from_the_paired_agent(self):
        schema = {"type": "object", "properties": {"report_id": {"type": "integer"}},
                  "required": ["report_id"], "additionalProperties": False}
        wanted = {"report_id": 27}
        self.model.extra_chunks = ["\n", json.dumps(wanted), "\n"]
        for output in ("", "json", "streaming-json", "streaming-messages-json"):
            with self.subTest(output=output):
                self.model.requests.clear()
                flags = ["--output-format", output] if output else []
                run = self.cli(*flags, "--json-schema", json.dumps(schema, indent=2), "-p", "Get the record")
                [req] = [r for r in self.model.requests if r.get("stream")]
                self.assertIn("report_id", str([m for m in req["messages"] if m["role"] == "user"]))
                if output.startswith("streaming"):
                    result = json.loads(run.stdout.splitlines()[-1])
                else:
                    result = json.loads(run.stdout)
                    self.assertIn(json.dumps(wanted), result["text"])
                if output == "streaming-messages-json":
                    self.assertFalse(result["is_error"])
                    self.assertEqual(result["structured_output"], wanted)
                else:
                    self.assertNotIn("structuredOutputError", result)
                    self.assertEqual(result["structuredOutput"], wanted)
                self.assertEqual(result["outcome"], "completed")

    def test_schema_mismatch_fails_even_if_the_model_completed(self):
        self.model.extra_chunks = ['{"code":"not an integer"}']
        doc = '{"type":"object","properties":{"code":{"type":"integer"}},"required":["code"]}'
        for output in ("json", "streaming-json", "streaming-messages-json"):
            with self.subTest(output=output):
                run = self.cli("--json-schema=" + doc, "-p", "Return a code", "--output-format", output, status=1)
                result = json.loads(run.stdout if output == "json" else run.stdout.splitlines()[-1])
                self.assertNotIn("structuredOutput", result)
                self.assertNotIn("structured_output", result)
                self.assertEqual(result["outcome"], "failed")
                self.assertEqual(result["terminalReason"], "structured_output_error")
                self.assertIn(b"schema", run.stderr)
                if output == "streaming-messages-json":
                    self.assertTrue(result["is_error"])
                    self.assertTrue(result["errors"])
                    self.assertEqual(result["subtype"], "error_max_structured_output_retries")
                else:
                    self.assertTrue(result["structuredOutputError"])

    def test_reject_schema_before_starting_a_model_turn(self):
        for doc in ("", "[]", "null", "{}", '{"type":"unknown"}', '{"type":"object"}\n{}'):
            with self.subTest(doc=doc):
                extra = ["--json-schema", "{}"] if doc == "{}" else []
                self.cli("--json-schema", doc, *extra, "-p", "not reached", status=2)
        self.cli("--json-schema", "{}", status=2)
        self.assertFalse(self.model.requests)

    def test_invalid_rules_stop_before_the_prompt(self):
        for flag in ("--allow", "--deny"):
            for value in ("", " ", "Write(", "(x)", "Write)", "Write\nRead", "x" * 2049):
                with self.subTest(flag=flag, value=value[:32]):
                    self.cli(flag, value, "-p", "not reached", status=2)
            self.cli(flag, "a" * 2048, flag, "b" * 2047, "-p", "not reached", status=2)
        self.assertFalse(self.model.requests)

    def test_bad_tool_selectors_stop_before_the_prompt(self):
        for spec in ("Agent(", "Agent()", "read,,ls", "Agent(explore,)", "write\nread", "Agent(x)tail"):
            with self.subTest(spec=spec):
                self.cli("--disallowed-tools", spec, "-p", "not reached", status=2)
        for flag in ("--no-ask-user", "--no-subagents"):
            self.cli(flag, flag, "-p", "not reached", status=2)
        self.cli("--tools", "ls", "--tools", "read", "-p", "not reached", status=2)
        self.assertFalse(self.model.requests)

    def turn(self, prompt, *options):
        self.model.requests.clear()
        result = self.cli(*options, "-p", prompt, "--output-format", "json")
        [request] = [r for r in self.model.requests if r.get("stream")]
        history = json.dumps([m["content"] for m in request["messages"] if m["role"] == "user"],
                             ensure_ascii=False)
        self.assertIn(prompt, history)
        return json.loads(result.stdout)["sessionId"], history

    def test_fork_requires_a_selected_parent(self):
        for flags, code in [(("--fork-session",), 1), (("--fork-session", "-c"), 1),
                            (("--fork-session", "--fork-session", "-c"), 2)]:
            with self.subTest(flags=flags):
                self.cli(*flags, "-p", "must not send", status=code)
                self.assertFalse(self.model.requests)

    def test_fork_latest_preserves_parent_and_continues_independent_history(self):
        parent, _ = self.turn("原始标记 wx12")
        transcript, = self.cwd.rglob(parent + ".jsonl")
        original = transcript.read_bytes()
        child, first = self.turn("子分支 q64", "--resume", parent, "--fork-session")
        self.assertNotEqual(child, parent)
        self.assertIn("原始标记 wx12", first)
        self.assertEqual(transcript.read_bytes(), original)
        resumed, second = self.turn("下一步 q89", "-r", child)
        self.assertEqual(resumed, child)
        self.assertIn("原始标记 wx12", second)
        self.assertIn("子分支 q64", second)
        grandchild, third = self.turn("继续并另存 q90", "--continue", "--fork-session")
        self.assertNotIn(grandchild, (parent, child))
        self.assertIn("下一步 q89", third)
        resumed, fourth = self.turn("原始分支 q91", "--resume", parent)
        self.assertEqual(resumed, parent)
        self.assertIn("原始标记 wx12", fourth)
        for word in ("q64", "q89", "q90"):
            self.assertNotIn(word, fourth)

    def test_session_id_creates_once_and_can_name_a_fork(self):
        sid = str(uuid.uuid4())
        parent, _ = self.turn("初始 d19", "--session-id=" + sid.upper())
        self.assertEqual(parent, sid)
        transcript, = self.cwd.rglob(parent + ".jsonl")
        original = transcript.read_bytes()
        child = str(uuid.uuid4())
        for args in [("-s", sid), ("--session-id", child, "--continue"),
                     ("-s", child, "-r", parent), ("--fork-session", "-r", parent, "-s", parent)]:
            with self.subTest(args=args):
                self.model.requests.clear()
                self.cli(*args, "-p", "ignored", status=1)
                self.assertFalse(self.model.requests)
                self.assertEqual(transcript.read_bytes(), original)
        chosen, history = self.turn("子会话 d20", "-s", child, "-c", "--fork-session")
        self.assertEqual(chosen, child)
        self.assertIn("初始 d19", history)
        self.assertEqual(transcript.read_bytes(), original)
        resumed, history = self.turn("继续 d21", "-r", child)
        self.assertEqual(resumed, child)
        self.assertIn("子会话 d20", history)

    def test_session_id_validates_before_opening_or_writing(self):
        sid = str(uuid.uuid4())
        for args in [("--session-id", "invalid"), ("-s", sid, "--session-id", sid), ("--session-id=",)]:
            with self.subTest(args=args):
                self.cli(*args, "-p", "ignored", status=2)
                self.assertFalse(self.model.requests)
        self.assertEqual(list(self.cwd.iterdir()), [])

    def test_existing_local_projection_is_never_reused_for_creation(self):
        sid, _ = self.turn("已有记录 e19")
        summary, = (self.home / ".aster/sessions").glob("*/" + sid + "/summary.json")
        chosen = str(uuid.uuid4())
        folder = summary.parent.with_name(chosen)
        folder.mkdir()
        (folder / "updates.jsonl").write_bytes(b"previous\n")
        self.model.requests.clear()
        self.cli("--session-id", chosen, "-p", "ignored", status=1)
        self.assertFalse(self.model.requests)
        self.assertFalse(list(self.cwd.rglob(chosen + ".jsonl")))
        self.assertEqual((folder / "updates.jsonl").read_bytes(), b"previous\n")
