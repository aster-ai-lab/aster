import json
from pathlib import Path
import tempfile
import unittest
from uuid import uuid4

from candidate import dump
import tui_deepseek as replay


class DeepSeekFixture(unittest.TestCase):
    def setUp(self):
        self.request = dict(model=replay.MODEL, stream=True, tools=[dict(function=dict(name=name))
                            for name in ("read", "bash")], messages=[])

    def test_turns_bind_the_generated_release_code_to_the_read_result(self):
        code = "RC-" + uuid4().hex
        steps = []
        messages = self.request["messages"]

        def ask(phase, text, tool_call=None):
            if tool_call:
                messages.append(dict(role="tool", content=text, tool_call_id=tool_call["id"]))
            else:
                messages.append(dict(role="user", content=text))
            actual, answer = replay.reply(self.request, steps)
            self.assertEqual(actual, phase)
            steps.append(actual)
            messages.append(dict(role="assistant", **answer))
            return answer

        self.assertEqual(ask("seed", replay.SEED + "4361, and nothing else. Do not use tools.")["content"],
                         "SEED-4361")
        self.assertEqual(ask("policy", replay.POLICY)["content"], "ADMITTED")
        read, = ask("read", replay.STEP)["tool_calls"]
        self.assertEqual(json.loads(read["function"]["arguments"]), {"file_path": "release.txt"})
        write, = ask("write", f"release code: {code}\n", read)["tool_calls"]
        self.assertEqual(json.loads(write["function"]["arguments"])["command"], f"printf '%s' '{code}' > report.txt")
        verify, = ask("bash", "Tool exit code: 0\n", write)["tool_calls"]
        self.assertEqual(json.loads(verify["function"]["arguments"])["command"], "test -f report.txt")
        ask("verified", "Tool exit code: 0\n", verify)
        self.request["tools"] = []
        messages.insert(0, dict(role="system", content="You are an evaluation assistant. Given a goal"))
        self.assertTrue(json.loads(ask("evaluation", "Check completion")["content"])["achieved"])
        self.assertEqual(steps, replay.STEPS)
        with self.assertRaises(ValueError):
            replay.reply(self.request, steps)

    def test_wrong_model_early_verdict_and_unlinked_or_failed_tools_are_rejected(self):
        for request in (self.request | dict(model="other"), self.request | dict(tools=[])):
            with self.assertRaises(ValueError):
                replay.reply(request, [])
        for name, stage, text, tool_id in (
            ("read", 3, "no release code", "id"),
            ("read", 3, "release code: RC-" + uuid4().hex, "other"),
            ("bash", 4, "Tool exit code: 1", "id"),
            ("bash", 5, "Permission declined", "id"),
        ):
            self.request["messages"] = [
                dict(role="assistant", tool_calls=[dict(id="id", function=dict(name=name))]),
                dict(role="tool", tool_call_id=tool_id, content=text)]
            with self.assertRaises(ValueError):
                replay.reply(self.request, replay.STEPS[:stage])


class DeepSeekAudit(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="DeepSeek 复核 ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.anchor = self.root / "anchor"
        self.anchor.write_bytes(b"fixture")
        self.pairs = {"A": {"build_id": "a"}, "B": {"build_id": "b"}}
        dump(self.root / "manifest.json", replay.manifest(self.pairs, self.anchor))
        for arm in self.pairs:
            folder = self.root / arm
            folder.mkdir()
            dump(folder / "status.json", dict(returncode=0, seconds=1.0, harness="ab" * 32))
            (folder / "test.log").write_text(
                f"test {replay.TEST} ... ok\ntest result: ok. 1 passed; 0 failed; 0 ignored;\n", encoding="utf-8")
            checks = [f"ORACLE test={replay.TEST} name={name} result=pass detail=fixture" for name in replay.ORACLES]
            checks.append(f"BOUND-GOAL-REAL model=deepseek/{replay.MODEL} total_ms=1")
            (folder / "test.stderr").write_text("\n".join(checks) + "\n", encoding="utf-8")
            calls = [dict(phase=name, model=replay.MODEL, request="cd" * 32) for name in replay.STEPS]
            (folder / "calls.jsonl").write_text("".join(json.dumps(r) + "\n" for r in calls), encoding="utf-8")
        dump(self.root / "report.json", replay.summarize(self.root))

    def test_missing_reordered_or_truncated_observations_do_not_pass(self):
        self.assertTrue(replay.check(self.root, self.pairs, self.anchor))
        for name in ("test.log", "test.stderr", "calls.jsonl"):
            path = self.root / "B" / name
            raw = path.read_bytes()
            lines = raw.splitlines(keepends=True)
            for changed in (lines[:-1], lines[1:], lines + lines[:1]):
                path.write_bytes(b"".join(changed))
                self.assertFalse(replay.summarize(self.root)["passed"])
            path.write_bytes(raw)

    def test_changed_evidence_or_stale_manifest_is_rejected(self):
        with self.assertRaises(ValueError):
            replay.check(self.root, {"A": self.pairs["B"], "B": self.pairs["A"]}, self.anchor)
        (self.root / "A" / "calls.jsonl").write_bytes(b"")
        with self.assertRaises(ValueError):
            replay.check(self.root, self.pairs, self.anchor)


if __name__ == "__main__":
    unittest.main()
