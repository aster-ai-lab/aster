"""Audit local copies of the Kimi receipts. No account or live requests are needed."""
import json
import os
from pathlib import Path
import shutil
import tempfile
import unittest

import bombadil
import k_bombadil_live as live


@unittest.skipUnless(os.environ.get("K_BOMBADIL_RESULTS") and os.environ.get("ASTER_K_PAIR"),
                     "requires a saved live run and its K pair")
class RecordedLive(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.base = Path(os.environ["K_BOMBADIL_RESULTS"]).resolve() / "kimi"
        cls.pair = Path(os.environ["ASTER_K_PAIR"]).resolve()
        cls.meta = json.loads((cls.pair.parent / "pair.json").read_bytes())
        cls.engine = bombadil.install()
        report = live.audit(cls.pair, cls.engine, cls.base, cls.meta)
        if report != json.loads((cls.base / "report.json").read_bytes()):
            raise AssertionError("Original live report changed")

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.copy = Path(tmp.name) / "kimi"
        shutil.copytree(self.base, self.copy)
        self.file = self.copy / "run.json"
        self.record = json.loads(self.file.read_bytes())
        self.aux = next(row for row in self.record["rows"] if not row["stream"])

    def rejected(self, reason):
        live.save(self.file, self.record)
        with self.assertRaisesRegex(ValueError, reason):
            live.audit(self.pair, self.engine, self.copy, self.meta)

    def test_missing_saved_title(self):
        del self.record["saved_title"]
        self.rejected("no persisted automatic title")

    def test_no_auxiliary_response(self):
        self.record["rows"] = [row for row in self.record["rows"] if row["stream"]]
        self.rejected("no persisted automatic title")

    def test_forced_tool_even_if_accepted(self):
        self.aux["tools"] = 1
        self.rejected("unexpected forced tool")

    def test_rejected_request_before_success(self):
        self.aux["status"] = 400
        self.rejected("failed auxiliary request")

    def test_incomplete_usage(self):
        self.aux["sent_usage"] = False
        self.rejected("auxiliary response not fully delivered")

    def test_wrong_model(self):
        self.aux["returned_model"] = "unrelated"
        self.rejected("auxiliary response not fully delivered")

    def test_followup_echoes_first_answer(self):
        main = [row for row in self.record["rows"] if row["stream"]]
        main[-1]["visible_sha256"] = main[1]["visible_sha256"]
        self.rejected("wrong upstream answer")
