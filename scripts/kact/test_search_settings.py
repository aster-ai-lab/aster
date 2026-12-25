"""Check that a fluent answer cannot mask selection or permission regressions."""
from unittest import TestCase
from unittest.mock import patch

from kimi import SELECTED
from search_settings import observe


class SearchSettings(TestCase):
    def test_configured_search_requires_an_independent_engine_receipt(self):
        engine = dict(shortcut="wiki", count=2, kind="success")
        proc = dict(selected_model=SELECTED, search_source="config", search_selected=["wiki"],
                    search_arguments=[dict(object=True, changes=[], missing=[])],
                    tools=[dict(name="web_search", status="completed")], search_observed=True,
                    search_engines=[engine])
        row = dict(case="web_config_enabled", arm="B", ok=True, processes=[proc])
        self.assertEqual(observe(row)["selected"], ["wiki"])
        for target, change in [(engine, dict(count=True)), (engine, dict(kind="failure")),
                               (proc, dict(approvals_selected=["allow-once"])), (proc, dict(search_engines=[])),
                               (proc, dict(search_source="request")), (proc, dict(search_selected=["bing"])),
                               (proc, dict(selected_model=None)), (proc, dict(search_observed=False))]:
            with self.subTest(change=change), patch.dict(target, change), self.assertRaises(ValueError):
                observe(row)

    def test_disabled_engines_require_failed_tool_and_zero_attempts(self):
        proc = dict(selected_model=SELECTED, search_source="config", search_selected=[], search_status="failed",
                    search_arguments=[dict(object=True, changes=[], missing=[])],
                    tools=[dict(name="web_search", status="failed")], search_engines=[])
        row = dict(case="web_config_invalid_disabled", arm="A", ok=True, processes=[proc])
        self.assertEqual(observe(row)["outcomes"], [])
        proc["search_engines"].append(dict(shortcut="wiki", kind="timeout", count=0))
        with self.assertRaises(ValueError):
            observe(row)

    def test_selected_disabled_engine_must_not_execute(self):
        from search_access import observe as access
        proc = dict(selected_model=SELECTED, search_source="request", search_selected=["wiki"], search_status="failed",
                    search_arguments=[dict(object=True, changes=[], missing=[])], search_exact=True,
                    tools=[dict(name="web_search", status="failed")], search_engines=[])
        row = dict(case="web_config_invalid_blocked", arm="A", ok=True, processes=[proc])
        self.assertTrue(access(row)["receipt_ok"])
        for changes in [dict(search_selected=[]), dict(search_source="config"), dict(search_exact=False),
                        dict(search_engines=[dict(shortcut="wiki", kind="timeout", count=0)])]:
            with self.subTest(changes=changes), patch.dict(proc, changes), self.assertRaises(ValueError):
                access(row)

    def test_export_rejects_undeclared_execution(self):
        import json
        import shutil
        import tempfile
        from pathlib import Path
        from browser_audit import audit

        src = Path(__file__).resolve().parents[2] / "docs/evidence/code/2026-12-23-aster-k/B23-settings"
        with tempfile.TemporaryDirectory() as work:
            export = shutil.copytree(src, Path(work) / "evidence")
            self.assertEqual(audit(export)["counts"]["both_pass"], 2)
            report = export / "capabilities.json"
            data = json.loads(report.read_bytes())
            row = next(r for r in data["search_settings"]["trials"] if r["case"] == "web_config_enabled" and r["ok"])
            row["outcomes"].append(dict(shortcut="bing", kind="success", count=1))
            report.write_text(json.dumps(data))
            with self.assertRaisesRegex(ValueError, "configured search execution"):
                audit(export)

    def test_zero_weight_requires_numeric_zero_and_unquoted_engine_names(self):
        import json
        from search_weights import scores, valid
        case = "web_weight_zero"
        def sample(number, engine="Wikipedia"):
            data = [dict(score=number, engines=[engine])] * 3
            return scores(json.dumps(dict(text=json.dumps(data))))
        self.assertTrue(valid(case, sample(0.0)))
        self.assertFalse(valid(case, sample(False)))
        self.assertFalse(valid(case, sample(3)))
        self.assertFalse(valid(case, sample(0, '"Wikipedia"')))
        self.assertFalse(valid(case, sample(0)[:2]))

    def test_paired_first_url_is_independent_of_each_models_reply(self):
        from pathlib import Path
        from browser_audit import audit
        root = Path(__file__).resolve().parents[2] / "docs/evidence/code/2026-12-23-aster-k"
        self.assertEqual(audit(root / "B24-weights")["incorrect_score_receipts"], [["web_weight_zero", "B"]])
        observed = audit(root / "B25-first")
        self.assertEqual(observed["counts"], {"both_pass": 3})
        self.assertEqual(observed["incorrect_score_receipts"], [])
        self.assertEqual(observed["same_first_url"],
                         {"web_weight_zero": False, "web_weight_half": True, "web_weight_scaled": True})
