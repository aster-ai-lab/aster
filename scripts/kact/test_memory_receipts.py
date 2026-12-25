import gzip
import hashlib
import json
from pathlib import Path
import tempfile
import unittest

import memory_receipts as receipts


class MemoryReceipts(unittest.TestCase):
    def setUp(self):
        self.rows = [dict(query=q, expected=k, limit=l, ids=[k], rank=1, ns=100)
                     for q,k,l in receipts.memory.queries(100)]

    def test_reject_modified_fixture_and_bad_ranks(self):
        for field, value in (("query", "wrong"), ("rank", True), ("ns", 0),
                             ("ids", ["unknown"]), ("ids", ["record-0"]*2)):
            with self.subTest(field=field), self.assertRaises(ValueError):
                receipts.summary([dict(self.rows[0], **{field:value})]+self.rows[1:])

    def test_archive_recomputation(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pins = dict(A="a"*64, B="b"*64, fixture="c"*64,
                        runner=receipts.sha(Path(receipts.bench.__file__)),
                        replay=receipts.sha(Path(receipts.memory.__file__)))
            rows = dict(A=self.rows, B=[dict(r, ns=200) for r in self.rows])
            summary = dict(arms={a:receipts.summary(rows[a]) for a in rows},
                           identical=1000, queries=1000, different=[])
            evidence = {}
            for i, order in enumerate(receipts.bench.ORDER):
                folder = root/f"{i}-{order}"
                folder.mkdir()
                for name, value in (("summary", summary), ("ranking-A", rows["A"]), ("ranking-B", rows["B"])):
                    raw = json.dumps(value).encode()
                    path = folder/(name+".json")
                    evidence[str(path.relative_to(root))] = hashlib.sha256(raw).hexdigest()
                    Path(str(path)+".gz").write_bytes(gzip.compress(raw))
            report = dict(schema="aster.k.memory-benchmark.v1", offline=True, release_eligible=False,
                          distinct_query_cases=1000, order=receipts.bench.ORDER, pins=pins, evidence=evidence,
                          metrics=receipts.bench.aggregate([rows]*4))
            def verify():
                (root/"report.json").write_text(json.dumps(report))
                return receipts.audit(root)
            self.assertFalse(verify()["throughput_pass"])
            report["metrics"]["throughput_pass"] = True
            with self.assertRaisesRegex(ValueError, "aggregate"):
                verify()
            report["metrics"]["throughput_pass"] = False
            evidence["0-AB/summary.json"] = "0"*64
            with self.assertRaisesRegex(ValueError, "digest"):
                verify()
