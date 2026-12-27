"""Negative controls for replay and reconciliation."""
import copy
import json
from pathlib import Path
import tempfile
from unittest.mock import patch
import unittest

from quality import check_trace, original_cases
from quality_report import append_recheck, check_desktop_transitions, read_services, reconcile


class EvidenceTests(unittest.TestCase):
    def test_confirmation_must_precede_resume(self):
        with tempfile.TemporaryDirectory() as tmp, patch("quality_report.identity", return_value={}), \
                patch("quality_report.sha", return_value="pin"):
            root = Path(tmp)
            apps = ("desktop", "work")
            replay = [dict(app=app, restarted=restart, prompts=1, observations=1, resumes=1,
                           host="pin", draft_preserved=True) for restart in (False, True) for app in apps]
            switched = [dict(app=app, host="pin", events=["held", "guarded", "released", "confirmed", "resume"])
                        for app in apps]
            def write(name, rows):
                (root/(name+".json")).write_text(json.dumps(dict(pair={}, results=rows, release_eligible=False)),
                                                  encoding="utf-8")
            write("recovery", replay)
            write("model-switch", switched)
            check_desktop_transitions(root, root)
            switched[0]["events"][-2:] = ["resume", "confirmed"]
            write("model-switch", switched)
            self.assertRaises(ValueError, check_desktop_transitions, root, root)
            switched[0]["events"][-2:] = ["confirmed", "resume"]
            write("model-switch", switched)
            replay[2]["observations"] = 2
            write("recovery", replay)
            self.assertRaises(ValueError, check_desktop_transitions, root, root)

    def test_partial_service_rerun_needs_evidence(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root/"models").mkdir()
            (root/"models.tsv").write_text("desktop notice-protocol 0 0.1\n", encoding="utf-8")
            rows = {}
            self.assertRaises(ValueError, read_services, root, rows, partial=True)
            (root/"models/desktop-notice-protocol.log").write_text("recorded", encoding="utf-8")
            read_services(root, rows, partial=True)
            self.assertEqual(rows["desktop/models/notice-protocol"][0], "ok")
            self.assertRaises(ValueError, read_services, root, rows, partial=True)

    def test_discovery_is_not_execution(self):
        rows = original_cases()
        self.assertEqual(len(rows), 304)
        self.assertRaises(ValueError, reconcile, rows, {})

    def test_skip_and_duplicate_controls(self):
        rows = [dict(id="A", original_skip=False), dict(id="B", original_skip=True)]
        results = dict(A=("ok", ""), B=("ignored", ""))
        self.assertEqual(reconcile(rows, results), {"ok": 1, "ignored": 1})
        self.assertRaises(ValueError, reconcile, rows + rows, results)
        self.assertRaises(ValueError, reconcile, rows, dict(results, A=("ignored", "")))
        self.assertRaises(ValueError, reconcile, rows, dict(results, A=("unknown", "")))
        self.assertRaises(ValueError, reconcile, rows, dict(results, C=("ok", "")))
        self.assertEqual(reconcile(rows, dict(results, A=("FAILED", "")))["FAILED"], 1)

    def test_isolated_rechecks_preserve_first_failures_and_skip_set(self):
        initial = {"index": ("FAILED", "original"), "account": ("ignored", "initial")}
        latest = initial.copy()
        append_recheck(initial, latest, {"index": ("ok", "new")})
        self.assertEqual(initial["index"], ("FAILED", "original"))
        self.assertEqual(latest["index"], ("ok", "new"))
        for cases in ({}, {"unknown": ("ok", "")}, {"index": ("ignored", "")}, {"account": ("ok", "")}):
            self.assertRaises(ValueError, append_recheck, initial, latest, cases)

    def test_validated_trace_includes_intermediate_transitions(self):
        actions = ["one", "two"]
        trace = [dict(index=i, metadata=dict(action=action, violations=[],
                  state=dict(total=2, passed=actions[:i], remaining=actions[i:])))
                 for i, action in enumerate([None, *actions])]
        check_trace(trace, actions, actions)
        self.assertRaises(ValueError, check_trace, trace[:-1], actions, actions)
        self.assertRaises(ValueError, check_trace, trace, actions, actions[::-1])
        for key, value in [("violations", ["bad"]), ("action", "two"), ("state", {})]:
            corrupt = copy.deepcopy(trace)
            corrupt[1]["metadata"][key] = value
            self.assertRaises(ValueError, check_trace, corrupt, actions, actions)

class RunnerTests(unittest.TestCase):
    def test_standalone_history_retains_and_rejects_service_failure(self):
        import quality_history as history
        from subprocess import CompletedProcess
        with tempfile.TemporaryDirectory() as tmp, patch("quality_history.inputs", return_value={}), \
                patch("quality_history.evidence", return_value={}), patch("subprocess.run") as call:
            pair = Path(tmp)
            out = pair/"full"
            def execute(cmd, **kwargs):
                if "--output" in cmd:
                    folder = cmd[cmd.index("--output")+1]
                    harness = folder/"B"/("shipped_tui_e2e"+history.EXE)
                    harness.parent.mkdir(parents=True)
                    harness.write_bytes(b"fixture")
                    suite = {"shipped_tui_e2e": {"harness_sha256": history.sha(harness)}}
                    (folder/"report.json").write_text(
                        json.dumps({"arms": {"B": {"suites": suite}}}), encoding="utf-8")
                return CompletedProcess(cmd, int(cmd[-1] == "office"))
            call.side_effect = execute
            self.assertRaises(ValueError, history.run, pair, out, pair/"anchor")
            self.assertEqual(json.loads((out/"history.json").read_bytes())["codes"]["office"], 1)
            self.assertEqual(call.call_args.args[0][-1], "interaction")
            self.assertEqual(call.call_args.kwargs["env"]["TEST_CONFIRM"], "0")

    def test_service_recheck_cannot_mask_contract_failure(self):
        import quality_report as report
        rows = [dict(id=k, original_skip=False) for k in ("contract", "desktop/office/docx")]
        with tempfile.TemporaryDirectory() as tmp, patch("sys.argv", ["report","--out",tmp,"--pair",tmp]), \
                patch("quality_report.original_cases", return_value=rows), patch("quality_report.identity"), \
                patch("quality_report.read_clients", return_value={r["id"]: ("ok","abc") for r in rows}), \
                patch("quality_report.audit_history"), patch("quality_report.read_contracts") as read:
            root = Path(tmp)
            (root/"feature-inventory.json").write_text(
                json.dumps(dict(historical=rows, tools=[], sdk={})), encoding="utf-8")
            (root/"full/rechecks/service-01").mkdir(parents=True)
            repeat = root/"full/service-rechecks/01"
            (repeat/"office").mkdir(parents=True)
            (repeat/"office.tsv").write_text("desktop docx 0 1.0\n", encoding="utf-8")
            (repeat/"office/desktop-docx.log").write_text("complete", encoding="utf-8")
            read.side_effect = lambda folder, client, result: result.update(contract=("FAILED", "def"))
            self.assertRaises(ValueError, report.main)
            self.assertFalse(json.loads((root/"quality.json").read_bytes())["accepted"])
            self.assertIn("def", (root/"coverage.csv").read_text(encoding="utf-8"))

    def test_all_generates_inputs_and_reconciles(self):
        import quality_runner
        from toolchain import ROOT
        with tempfile.TemporaryDirectory(dir=ROOT/"target") as tmp, \
                patch("sys.argv", ["quality_runner", "all", "--pair", tmp, "--out", tmp]), \
                patch("sys.platform", "darwin"), patch.dict("os.environ", {}), \
                patch("quality_report.check_desktop_transitions"), \
                patch("quality_runner.run") as run, patch("subprocess.run"):
            quality_runner.main()
            steps = [c.args[0] for c in run.call_args_list]
            self.assertIn("quality_history", steps)
            self.assertEqual(steps.count("desktop_checks"), 2)
            self.assertEqual(steps[-1], "quality_report")
            self.assertTrue(any("--audit" in c.args for c in run.call_args_list
                                if c.args[0] == "desktop_checks"))

    def test_goal_isolated_summary_must_match(self):
        from quality_report import read_goal
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/"goal.log"
            key = "shipped_tui_e2e/goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal"
            line = "test "+key.split("/")[1]+" ... ok\n"
            summary = "test result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 67 filtered out;\n"
            for body in (line, line+line+summary, line+summary+summary,
                         line+summary.replace("1 passed", "2 passed"), line.replace("goal_setup", "x")+summary):
                path.write_text(body, encoding="utf-8")
                self.assertRaises(ValueError, read_goal, path, {key: ("ignored", "")})
            path.write_text(line+summary, encoding="utf-8")
            results = {key: ("ignored", "")}
            read_goal(path, results)
            self.assertEqual(results[key][0], "ok")

    def test_soak_rejects_short_or_stalled_run(self):
        from quality_soak import validate
        sample = lambda i: dict(batch=i, elapsed=i*2.0, batch_ms=1.5, rss_kib=1234)
        self.assertRaises(ValueError, validate, [sample(1)], 86400)
        self.assertRaises(ValueError, validate, [sample(1), sample(3)], 5)
        self.assertRaises(ValueError, validate, [sample(1), dict(sample(2), elapsed=700)], 6)
        self.assertEqual(validate([sample(1), sample(2)], 4)["batches"], 2)
        impossible = [dict(sample(i), elapsed=60*i, batch_ms=60000) for i in range(1, 1441)]
        self.assertRaises(ValueError, validate, impossible, 86400)
        self.assertRaises(ValueError, validate, [sample(1), dict(sample(2), elapsed=3)], 3)

    def test_history_rejects_changed_input_log_and_nonzero_exit(self):
        import quality_history
        with tempfile.TemporaryDirectory() as tmp, \
                patch("quality_history.inputs", return_value={"pair": "current"}), \
                patch("quality_history.evidence", return_value={"models.tsv": "original"}):
            root = Path(tmp)
            codes = dict.fromkeys([*quality_history.GROUPS, "goal", *quality_history.SERVICES], 0)
            receipt = dict(inputs={"pair": "current"}, logs={"models.tsv": "original"},
                           codes=codes, release_eligible=False)
            path = root/"history.json"
            path.write_text(json.dumps(receipt), encoding="utf-8")
            quality_history.audit(root, root)
            for change in [dict(inputs={"pair": "old"}), dict(logs={}),
                           dict(codes=dict(codes, office=1)), dict(release_eligible=True)]:
                path.write_text(json.dumps(receipt | change), encoding="utf-8")
                self.assertRaises(ValueError, quality_history.audit, root, root)

    def test_effects_have_distinct_tool_paths(self):
        from command_contracts import TOOLS
        from quality_external import ACTIONS, effect_driver, FILE_TOOLS
        with tempfile.TemporaryDirectory() as tmp:
            probes = effect_driver(Path(tmp))
            exercised = {name for case, calls in probes.CASES.items() if not case.endswith("-denied")
                         for name, _ in calls}
            self.assertEqual(set(TOOLS) - exercised - set(FILE_TOOLS), {"download", "web_fetch"})
            self.assertEqual(len(set(ACTIONS["effects"])), 26)
            self.assertEqual(len(ACTIONS["tools"]), 29)
