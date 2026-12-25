"""Check that recomputing the ledger hash cannot hide inconsistent probe evidence."""
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from search_live_audit import audit, digest, HERE

BASE = HERE.parents[1]/"docs/evidence/code/2026-12-23-aster-k"
A = "b5c7a875472461d790aed6558b400cc310a4420aaf393c492a022279c250b764"


class SearchLedger(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        self.build = BASE/"B41-validation/build.json"
        self.original = BASE/"B41-validation/green"

    def verify(self, change):
        report = json.loads((self.original/"report.json").read_bytes())
        rows = list(map(json.loads, (self.original/"trials.jsonl").read_bytes().splitlines()))
        change(report, rows)
        ledger = self.folder/"trials.jsonl"
        ledger.write_text("".join(json.dumps(row)+"\n" for row in rows))
        report["trials"] = digest(ledger)
        (self.folder/"report.json").write_text(json.dumps(report))
        return audit(self.folder, A, self.build)

    def test_archived_result(self):
        result = self.verify(lambda report, rows: None)
        self.assertEqual(result["end_chunk_failures"], {"A": 0, "B": 1})
        self.assertEqual(result["passed"], {"A": 2, "B": 2})
        self.assertEqual(result["requests"], 12)
        self.assertAlmostEqual(result["upper_B_over_A"], 922/715)

    def test_reject_altered_receipts(self):
        for field, value in [("sent_usage", False), ("returned_model", "other"), ("input_tokens", 0),
                             ("failed_write_at", "body"), ("status", 429), ("sent_finish", False)]:
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.verify(lambda report, rows: rows[1]["requests"][0].update({field:value}))

    def test_reject_altered_run(self):
        for change in [lambda r,t: t.reverse(), lambda r,t: t[1]["steps"][0].update(bits="000"),
                       lambda r,t: t[0].update(arm="B"), lambda r,t: r["pins"].update(B=A),
                       lambda r,t: r["cost"].update(upper_B_over_A=0),
                       lambda r,t: r["usage"]["B"]["counted"].update(output=0)]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.verify(change)

    def test_incomplete_trace_is_a_failure(self):
        self.original = BASE/"B42-limits/green"
        self.build = BASE/"B42-limits/build.json"
        result = self.verify(lambda report, rows: None)
        self.assertEqual(result["incomplete_trials"], 1)
        self.assertEqual(result["passed"], {"A": 2, "B": 1})
        with self.assertRaises(ValueError):
            self.verify(lambda report, rows: rows[2].update(ok=True))

    def test_reproduce_failure(self):
        result = audit(BASE/"B42-limits/red", A, self.build)
        self.assertEqual(result["passed"], {"A": 2, "B": 0})
        self.assertFalse(result["release_eligible"])


if __name__ == "__main__":
    unittest.main()
