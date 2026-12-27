import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from candidate import dump
import tui_cursor as check


def request(prompt, *, model="gpt-5.2", tool_result=None):
    history = [dict(role="user", content=[dict(type="text", text=prompt)])]
    if tool_result is not None:
        history.extend([dict(role="assistant", content=[dict(type="tool_use", name="read", id="r",
                                                             input=dict(file_path="input.txt"))]),
                        dict(role="user", content=[dict(type="tool_result", tool_use_id="r", content=tool_result)])])
    text = "Continue\n" + json.dumps(dict(messages=history, system="fixture"))
    action = dict(userMessage=dict(mode="ASK", text=text), requestContext=dict(webSearchEnabled=False,
                                                                                webFetchEnabled=False))
    tools = [dict(name=name, providerIdentifier="aster", toolName=name) for name in ("read", "write")]
    return dict(modelDetails=dict(modelId=model), requestedModel=dict(modelId=model),
                action=dict(userMessageAction=action), mcpTools=dict(mcpTools=tools))


class CursorReplayTests(unittest.TestCase):
    def test_environment_excludes_host_account_and_endpoint(self):
        with tempfile.TemporaryDirectory(prefix="Cursor tests 名 ") as tmp, patch.dict(os.environ, {
                "CURSOR_API_ENDPOINT": "https://host.invalid", "ASTER_CURSOR_TOKEN_FILE": "/host/token",
                "ASTER_ACP_AGENT_BIN": "/host/agent", "HTTPS_PROXY": "https://host.invalid"}):
            root = Path(tmp).resolve()
            work, env = check.fixture(root, 12345, "auto")
            self.assertEqual(work, root / "workspace")
            self.assertNotIn("ASTER_ACP_AGENT_BIN", env)
            self.assertNotIn("HTTPS_PROXY", env)
            self.assertEqual(env["CURSOR_API_ENDPOINT"], "http://127.0.0.1:12345")
            for key in ("HOME", "ASTER_HOME", "ASTER_CONFIG", "ASTER_CURSOR_HOME",
                        "ASTER_CURSOR_TOKEN_FILE", "ASTER_CURSOR_MODELS_FILE"):
                self.assertTrue(Path(env[key]).is_relative_to(root))
            self.assertEqual((work / "sentinel.txt").read_bytes(), b"unchanged")

    def test_requested_model_user_prompt_and_native_tools_are_mandatory(self):
        model = "composer-2.5"
        packet = request(check.QUESTION, model=model)
        self.assertEqual(check.validate_run(packet, model, check.QUESTION, 0, "")[0],
                         packet["mcpTools"]["mcpTools"])
        for mutated in (request(check.QUESTION), request("Reply with pong", model=model),
                        packet | dict(requestedModel=dict(modelId="auto")),
                        packet | dict(mcpTools=dict(mcpTools=[]))):
            with self.assertRaises(ValueError):
                check.validate_run(mutated, model, check.QUESTION, 0, "")
        with self.assertRaises(ValueError):
            check.validate_run(packet, model, check.QUESTION, 1, "")

    def test_require_a_successful_correlated_read_before_write(self):
        marker = "cursor-tools-random\n"
        good = f"Tool exit code: 0\n     1\t{marker}"
        packet = request(check.COPY, tool_result=good)
        self.assertEqual(check.validate_run(packet, "gpt-5.2", check.COPY, 1, marker)[2], [0])
        for bad in (None, marker, good.replace("code: 0", "code: 1"), good.replace(marker, "different\n")):
            with self.assertRaises(ValueError):
                check.validate_run(request(check.COPY, tool_result=bad), "gpt-5.2", check.COPY, 1, marker)
        data = packet["action"]["userMessageAction"]["userMessage"]
        data["text"] = data["text"].replace('"tool_use_id": "r"', '"tool_use_id": "other"')
        with self.assertRaises(ValueError):
            check.validate_run(packet, "gpt-5.2", check.COPY, 1, marker)

    def test_both_native_models_needed_and_each_case_reported(self):
        rows = [dict(case=case, model=model, differences=[]) for case, models in check.CASES.items()
                for model in models]
        self.assertEqual(len(rows), 4)
        self.assertEqual(check.coverage(rows), {check.SELECTED: True, check.NATIVE: True, check.TOOLS: True})
        for incomplete in (rows[:-1], rows[:2] + rows[3:], [rows[1], *rows[1:]], list(reversed(rows))):
            with self.assertRaises(ValueError):
                check.coverage(incomplete)
        for index in (1, 2):
            failed = rows.copy()
            failed[index] = failed[index] | dict(differences=["A-contract", "B-contract"])
            self.assertFalse(check.coverage(failed)[check.NATIVE])


class CursorAuditTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="Cursor 回放 ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.anchor = self.root / "anchor"
        self.anchor.write_bytes(b"test")
        self.arms = {arm: dict(build_id=arm) for arm in "AB"}
        dump(self.root / "manifest.json", check.manifest(self.arms, self.anchor))
        self.trials = self.root / "trials.jsonl"
        self.rows = []
        for case, models in check.CASES.items():
            for model in models:
                if case == check.TOOLS:
                    fields = dict(runs=["read", "write", "copied"], tools=["read", "write"], bytes_verified=True,
                                  output_sha256="de" * 32, exit_codes=[0, 0])
                else:
                    fields = dict(runs=["pong"], answer="pong", cursor_label=True, child_verified=True, exit_codes=[])
                results = {a: dict(**fields, faults=[], sentinel_unchanged=True,
                                   request_sha256=[a * 64] * len(fields["runs"])) for a in self.arms}
                self.rows.append(dict(case=case, model=model, arms=results, differences=[]))
        self.save()
        dump(self.root / "report.json", check.summarize(self.root))

    def save(self):
        self.trials.write_text("".join(json.dumps(r) + "\n" for r in self.rows), encoding="utf-8")

    def test_recompute_paired_results_even_if_both_arms_have_the_same_fault(self):
        self.assertTrue(check.check(self.root, self.arms, self.anchor))
        for index, key, bad in ((0, "cursor_label", False), (1, "request_sha256", []), (1, "answer", "other"),
                                (2, "child_verified", False), (2, "sentinel_unchanged", False),
                                (3, "exit_codes", [0, 1]), (3, "tools", ["write", "read"]),
                                (3, "bytes_verified", False)):
            row = self.rows[index]
            old = {arm: values[key] for arm, values in row["arms"].items()}
            for values in row["arms"].values():
                values[key] = bad
            self.save()
            with self.subTest(key=key), self.assertRaises(ValueError):
                check.check(self.root, self.arms, self.anchor)
            for arm, values in row["arms"].items():
                values[key] = old[arm]

    def test_changed_inputs_and_missing_evidence_are_rejected(self):
        with self.assertRaises(ValueError):
            check.check(self.root, dict(A=self.arms["B"], B=self.arms["A"]), self.anchor)
        self.rows[1]["arms"]["B"]["request_sha256"] = ["12" * 32]
        self.save()
        with self.assertRaises(ValueError):
            check.check(self.root, self.arms, self.anchor)
        self.rows.pop()
        self.save()
        with self.assertRaises(ValueError):
            check.check(self.root, self.arms, self.anchor)

    def test_account_for_both_native_models_before_accepting(self):
        self.rows[2]["arms"]["B"]["cursor_label"] = False
        self.rows[2]["differences"] = ["B-contract", "observations"]
        self.save()
        report = check.summarize(self.root)
        dump(self.root / "report.json", report)
        self.assertEqual(report["passed"], 3)
        self.assertFalse(report["cases"][check.NATIVE])
        self.assertFalse(check.check(self.root, self.arms, self.anchor))


if __name__ == "__main__":
    unittest.main()
