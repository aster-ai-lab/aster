"""Offline checks for live Moli engine receipts."""
from unittest import TestCase
from unittest.mock import patch

from feature_report import browser_observation
from kimi import SELECTED


class BrowserEvidence(TestCase):
    def test_headless_success_requires_a_verified_browser_and_observed_results(self):
        manifest = dict(browser_sha256="b"*64, archive_sha256="a"*64)
        args = dict(object=True, changes=[], missing=[])
        engine = dict(shortcut="bing_browser", kind="success", count=2)
        proc = dict(selected_model=SELECTED, tools=[dict(name="web_search", status="completed")],
                    search_observed=True, search_engines=[engine], search_arguments=[args],
                    approvals_selected=["allow-once"])
        trial = dict(case="web_engine_bing_browser", arm="B", browser_sha256="b"*64, processes=[proc], ok=True)
        self.assertEqual(browser_observation(manifest, trial)["result_count"], 2)
        for field, changes in [(trial, dict(browser_sha256="c"*64)), (proc, dict(approvals_selected=[])),
                               (engine, dict(count=0)), (engine, dict(count=True)), (engine, dict(shortcut="bing")),
                               (proc, dict(search_observed=False)), (proc, dict(search_engines=[engine, engine])),
                               (args, dict(changes=["engines"])), (proc, dict(selected_model="different"))]:
            with self.subTest(changes=changes), patch.dict(field, changes), self.assertRaises(ValueError):
                browser_observation(manifest, trial)
        with patch.dict(manifest, browser_consent="explicit_host_no_download"):
            with self.assertRaises(ValueError):
                browser_observation(manifest, trial)
            with patch.dict(proc, approvals_selected=[]):
                self.assertTrue(browser_observation(manifest, trial)["success"])
        with patch.dict(trial, arm="A"), patch.dict(proc, approvals_selected=[]):
            self.assertTrue(browser_observation(manifest, trial)["success"])
        with patch.dict(trial, ok=False, processes=[]):
            self.assertFalse(browser_observation(manifest, trial)["success"])


class BrowserExportAudit(TestCase):
    def test_sealed_pairs_detect_rewritten_meter_and_proof(self):
        import hashlib
        import json
        import shutil
        import tempfile
        from pathlib import Path
        from browser_audit import audit

        src = Path(__file__).resolve().parents[2] / "docs/evidence/code/2026-12-23-aster-k/B21-search"
        with tempfile.TemporaryDirectory() as work:
            export = shutil.copytree(src, Path(work) / "evidence")
            self.assertEqual(audit(export)["counts"], dict(both_pass=3, both_fail=1))
            report = export / "capabilities.json"
            original = json.loads(report.read_bytes())
            data = export / "requests.csv"
            raw = data.read_bytes()
            altered = raw.replace(b",6523,6144,", b",6524,6144,", 1)
            self.assertNotEqual(raw, altered)
            data.write_bytes(altered)
            with self.assertRaisesRegex(ValueError, "digest"):
                audit(export)
            original["artifacts"][data.name] = hashlib.sha256(altered).hexdigest()
            report.write_text(json.dumps(original))
            with self.assertRaisesRegex(ValueError, "uncached_input"):
                audit(export)
            (export / "proof.cert").write_bytes(b"wrong")
            with self.assertRaisesRegex(ValueError, "binding"):
                audit(export)
