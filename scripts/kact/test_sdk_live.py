"""Exercise the same SDK ledger reducer used by kact without contacting a model."""
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import sdk_live as sdk
import sdk_report as export


class SdkReceipts(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.object(sdk.metrics, "BOOTSTRAPS", 100))
        self.rows = []
        for i, case in enumerate(sdk.CASES):
            digest = sdk.kimi.digest(case.encode())
            for arm in ("AB" if i % 2 == 0 else "BA"):
                call = dict(status=200, model=sdk.kimi.MODEL, returned_model=sdk.kimi.MODEL,
                            stream=True, has_prompt=True, sent_finish=True, sent_usage=True,
                            request_sha256=digest, response_sha256=digest,
                            input_tokens=30 if arm == "A" else 25, cached_tokens=20, output_tokens=3)
                self.rows.append(dict(case=case, arm=arm, repeat=0, requests=[call], ms=1,
                                      selected_model=sdk.kimi.SELECTED, ok=True, functional_ok=True, failed=[],
                                      prompt_sha256=digest, followup_sha256=digest, expected_sha256=digest,
                                      fixture_sha256=digest, control_sha256=digest))

    def test_measured_ledger_and_failed_pairs_are_retained(self):
        self.rows[0].update(ok=False, functional_ok=False, failed=["resume"])
        report = sdk.report(self.rows, 1)
        self.assertEqual(report["pairs"], {"B_only": 1, "both_pass": len(sdk.CASES) - 1})
        self.assertEqual(report["cost"]["upper_B_over_A"], 1)
        self.assertEqual(report["arms"]["B"]["usage"]["measured"]["uncached_input"], 5 * len(sdk.CASES))
        self.assertFalse(report["release_eligible"])

    def test_invalid_shape(self):
        for rows in (self.rows[:-1], self.rows + self.rows[:1], [*self.rows[1:2], self.rows[0], *self.rows[2:]]):
            with self.assertRaises(ValueError):
                sdk.report(rows, 1)
        for number in (False, 0, -2):
            with self.assertRaises(ValueError):
                sdk.report(self.rows, number)

    def test_unpaired_synthetic_inputs(self):
        for key in ("prompt_sha256", "expected_sha256", "control_sha256", "followup_sha256", "fixture_sha256"):
            with self.subTest(key=key), patch.dict(self.rows[1], {key: "1"*64}), self.assertRaises(ValueError):
                sdk.report(self.rows, 1)

    def test_missing_both_fingerprints_is_not_an_exact_match(self):
        for case, field in (("context", "prompt_sha256"), ("steer_allow", "control_sha256"),
                            ("mcp", "fixture_sha256"), ("verification", "fixture_sha256"),
                            ("package", "fixture_sha256"), ("runtime", "fixture_sha256")):
            rows = [dict(row) for row in self.rows]
            for row in rows:
                if row["case"] == case:
                    del row[field]
            with self.subTest(case=case), self.assertRaises(ValueError):
                sdk.report(rows, 1)

    def test_success_without_a_complete_matching_receipt_is_rejected(self):
        for changes in ({"cached_tokens": None}, {"cached_tokens": 31}, {"input_tokens": True},
                        {"sent_usage": False}, {"model_changed": True}, {"returned_model": "wrong"},
                        {"request_sha256": ""}, {"response_sha256": ""}, {"has_prompt": False}):
            with patch.dict(self.rows[0]["requests"][0], changes), self.assertRaises(ValueError):
                sdk.report(self.rows, 1)
        for changes in ({"failed": ["vendor"]}, {"functional_ok": False}, {"requests": []},
                        {"selected_model": "wrong"}, {"ok": 1}):
            with patch.dict(self.rows[0], changes), self.assertRaises(ValueError):
                sdk.report(self.rows, 1)

    def test_failed_requests_prevent_a_cost_bound(self):
        self.rows[0].update(ok=False, functional_ok=False, failed=["timeout"], requests=[{"status": 504}])
        report = sdk.report(self.rows, 1)
        self.assertIsNone(report["cost"]["upper_B_over_A"])
        self.assertEqual(report["cost"]["status"], "missing_totals")

    def test_hyphen_diagnostic_does_not_replace_original_case(self):
        code = "cedar-7a"
        self.assertIn("without any punctuation", sdk.task("context", code))
        self.assertIn("including its internal hyphen", sdk.task("context_hyphen", code))
        self.assertNotIn(code, sdk.task("governance", code))
        self.assertNotIn(code, sdk.task("verification", code))
        self.assertEqual(len(sdk.CASES), len(set(sdk.CASES)))

    def test_context_and_task_witnesses_come_from_the_provider(self):
        code = "Parcel7b"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for case, fixture, path in (("package", sdk.handbook, "document.json"),
                                        ("runtime", sdk.projection, "execution.json")):
                with self.subTest(case=case):
                    self.assertNotIn(code, sdk.task(case, code))
                    digest = fixture(root, code)
                    self.assertIn(code, (root / path).read_text())
                    self.assertEqual(digest, fixture(root, code))
                    self.assertNotEqual(digest, fixture(root, "Parcel7c"))

    def test_offline_export_recomputes_and_filters_receipts(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        dest = root / "public"
        token = "do-not-export"
        self.rows[0].update(workspace=token, observations={"new_field": token}, operations={"host": token})
        self.rows[0]["requests"][0].update(raw_prompt=token, finish=token)
        (root / "inventory.json").write_text("{}")
        (root / "trials.jsonl").write_text("".join(json.dumps(row) + "\n" for row in self.rows))
        digest = export.sha(root / "inventory.json")
        build = dict(compiler=digest, k_sources=digest, anchor=digest, target_lock=digest, inventory=digest,
                     probe=digest, dispatch=digest, binaries=dict(A=digest, B=digest), target="darwin-arm64")
        export.dump(root / "manifest.json", dict(schema="aster.k.sdk-test.v2", live=True, release_eligible=False,
                    model=dict(identifier=sdk.kimi.SELECTED, source="~/.aster/config.acl"),
                    cases=sdk.CASES, repeat=1, build=build))
        saved = sdk.report(self.rows, 1)
        saved.update(manifest=export.sha(root / "manifest.json"), trials=export.sha(root / "trials.jsonl"))
        export.dump(root / "report.json", saved)
        export.export(root, dest)
        for path in dest.iterdir():
            self.assertNotIn(token, path.read_text())
        data = export.rows(dest / "trials.jsonl")
        self.assertEqual(data[0]["requests"][0]["finish"], "other")
        for field, value in (("cached_tokens", 3), ("model", "wrong"), ("unlisted", 1)):
            with self.subTest(field=field), patch.dict(data[0]["requests"][0], {field: value}):
                (dest / "trials.jsonl").write_text("".join(json.dumps(row) + "\n" for row in data))
                metrics = export.read(dest / "metrics.json")
                metrics["trials"] = export.sha(dest / "trials.jsonl")
                export.dump(dest / "metrics.json", metrics)
                with self.assertRaises(ValueError):
                    export.audit(dest)

    def test_export_rejects_unexpected_types_names_and_duplicate_keys(self):
        for field, value in (("ms", float("nan")), ("ms", True), ("case", "private value"),
                             ("failed", ["private value"]), ("ok", 1), ("fixture_sha256", "private value")):
            with self.subTest(field=field), patch.dict(self.rows[0], {field: value}), self.assertRaises(ValueError):
                export.redact(self.rows[0])
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        path = root / "trials.jsonl"
        path.write_text('{"input_tokens":2,"input_tokens":3}\n')
        with self.assertRaises(ValueError):
            export.rows(path)


if __name__ == "__main__":
    unittest.main()
