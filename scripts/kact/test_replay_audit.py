"""Archived replays must still satisfy the framing oracle after re-sealing."""
import gzip
import hashlib
import json
from pathlib import Path
import shutil
import tempfile
from unittest import TestCase

from replay_audit import audit


class ReplayAudit(TestCase):
    def test_edited_reply_rejected_after_rehash(self):
        source = Path(__file__).resolve().parents[2] / "docs/evidence/code/2026-12-23-aster-k/B28-replay/wire"
        self.assertEqual(audit(source)["pairs"], 2080)
        with tempfile.TemporaryDirectory() as tmp:
            copy = shutil.copytree(source, Path(tmp)/"run")
            data = copy / "trials.jsonl.gz"
            rows = gzip.decompress(data.read_bytes()).splitlines(keepends=True)
            # Alter both arms identically. Pairwise equality alone cannot catch this.
            for index in (0, 2080):
                row = json.loads(rows[index])
                row["response"]["result"]["ok"] = False
                rows[index] = json.dumps(row).encode() + b"\n"
            raw = b"".join(rows)
            data.write_bytes(gzip.compress(raw))
            report = copy / "report.json"
            summary = json.loads(report.read_bytes())
            summary["trials"] = hashlib.sha256(raw).hexdigest()
            report.write_text(json.dumps(summary))
            with self.assertRaisesRegex(ValueError, "reply"):
                audit(copy)
