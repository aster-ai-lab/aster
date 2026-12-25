"""Offline regression tests using public synthetic search fixtures and redacted receipts."""
import gzip
import hashlib
import json
from pathlib import Path
import unittest

from search_challenge_ab import corpus
from search_interstitial_live import metrics, receipt
from toolchain import sha


BASE = Path(__file__).resolve().parents[2]/"docs/evidence/code/2026-12-23-aster-k"


class Interstitial(unittest.TestCase):
    def test_classifier_corpus(self):
        root = BASE/"B45-challenge/corrected"
        report = json.loads((root/"report.json").read_bytes())
        data = gzip.decompress((root/"trials.json.gz").read_bytes())
        self.assertEqual(hashlib.sha256(data).hexdigest(), report["trials"])
        rows = json.loads(data)
        self.assertEqual(len(rows), 382)
        self.assertEqual(len({x["engine"] for x in rows}), 8)
        for (packet, expected), row in zip(corpus(), rows, strict=True):
            self.assertEqual(row, dict(**packet, expected=expected, A=expected, B=expected))

    def test_challenge_does_not_count_as_retrieval(self):
        root = BASE/"B47-interstitial/live"
        report = json.loads((root/"report.json").read_bytes())
        self.assertEqual(metrics(root), report)
        for arm in "AB":
            self.assertTrue(report["challenge"][arm])
            self.assertFalse(report["retrieval"][arm])
        build = json.loads((root.parent/"build.json").read_bytes())
        row = json.loads((root/"B.json").read_bytes())
        self.assertEqual(row["binary"], build["k"]["sha256"])
        self.assertEqual(row["engine"]["status"], 202)
        self.assertEqual(sha(root/"B.json"), report["trials"]["B"])

    def test_reject_conflicting_status(self):
        engine = dict(shortcut="ddg", kind="failure", failure_kind="challenge",
                      http_status=202, result_count=0)
        failure = dict(kind="challenge", http_status=429, transient=True)
        with self.assertRaisesRegex(ValueError, "inconsistent_failure"):
            receipt(dict(engine_outcomes=[engine], engine_failures=[failure]))
