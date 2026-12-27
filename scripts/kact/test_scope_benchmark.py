import json
from pathlib import Path
import tempfile
from unittest import TestCase

from scope_benchmark import fixture, MIB, metrics, ROW_SIZE, SAMPLES


class ScopeBenchmark(TestCase):
    def test_prefix_excludes_only_final_close(self):
        with tempfile.TemporaryDirectory(prefix="合成 事实 ") as tmp:
            folder = Path(tmp)
            pins = fixture(folder, MIB)
            raw = (folder / "scope.jsonl").read_bytes()
            self.assertEqual(len(raw), MIB)
            self.assertTrue(raw.endswith(b"\n"))
            rows = raw.splitlines(keepends=True)
            self.assertEqual(len(rows), MIB // ROW_SIZE)
            self.assertEqual((folder / "prefix.jsonl").read_bytes(), b"".join(rows[:-1]))
            entries = [json.loads(row) for row in rows]
            self.assertEqual([e["seq"] for e in entries], list(range(1, len(entries) + 1)))
            self.assertEqual(entries[0]["type"], "scope.open")
            self.assertEqual(entries[-1]["type"], "scope.close")
            self.assertEqual(entries[0]["payload"]["summary"], "合成回放")
            self.assertEqual(entries[14]["payload"]["scope_id"], entries[-1]["payload"]["scope_id"])
            self.assertEqual(fixture(folder, MIB), pins)

    def test_small_samples_keep_reporting_limits(self):
        values = list(range(1, SAMPLES + 1))
        result = metrics(reversed(values))
        self.assertEqual(result["observed_rank_29"], 29)
        self.assertEqual(result["observed_rank_30"], 30)
        self.assertEqual(result["distribution"]["p50"], 15)
        self.assertIsNone(result["distribution"]["p95"])
        self.assertIsNone(result["distribution"]["p99"])
        for invalid in (values[:-1], values + [1], [0] + values[1:], [-1] + values[1:]):
            with self.assertRaises(ValueError):
                metrics(invalid)
