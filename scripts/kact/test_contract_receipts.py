import gzip
import hashlib
import json
from pathlib import Path
import shutil
import tempfile
import unittest

from contract_receipts import audit, ledger_digest
from replay_matrix import GROUPS, closure


class ContractReceipts(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.d = Path(tmp.name)/"copy"
        source = Path(__file__).resolve().parents[2]/"docs/evidence/code/2026-12-26-k-enterprise-quality/replay/replay-sessions"
        shutil.copytree(source, self.d)
        # Re-pin the temporary fixture's script closure to current scripts/kact
        # so audit() is tested against live scripts without mutating historical evidence.
        manifest = self.d / "manifest.json"
        data = json.loads(manifest.read_bytes())
        data["scripts"] = closure(GROUPS[data["group"]])
        manifest.write_text(json.dumps(data))
        receipt = self.d / "report.json"
        report = json.loads(receipt.read_bytes())
        report["manifest"] = hashlib.sha256(manifest.read_bytes()).hexdigest()
        receipt.write_text(json.dumps(report))

    def test_verified(self):
        self.assertEqual(audit(self.d)["suites"], 6)

    def test_changed_script_even_with_rehashed_manifest(self):
        manifest = self.d / "manifest.json"
        data = json.loads(manifest.read_bytes())
        data["scripts"]["toolchain"] = "0" * 64
        manifest.write_text(json.dumps(data))
        receipt = self.d / "report.json"
        report = json.loads(receipt.read_bytes())
        report["manifest"] = hashlib.sha256(manifest.read_bytes()).hexdigest()
        receipt.write_text(json.dumps(report))
        with self.assertRaisesRegex(ValueError, "manifest_or_scripts_changed"):
            audit(self.d)

    def test_changed_log(self):
        (self.d/"goal_events.log").write_text("OK")
        with self.assertRaises(ValueError):
            audit(self.d)

    def test_missing_file_and_receipt(self):
        (self.d/"worktree_contracts/BB-wal.json").unlink()
        p = self.d/"report.json"
        r = json.loads(p.read_bytes())
        del r["results"]["worktree_contracts"]["evidence"]["worktree_contracts/BB-wal.json"]
        p.write_text(json.dumps(r))
        with self.assertRaises(ValueError):
            audit(self.d)

    def test_failed_exit(self):
        p = self.d/"report.json"
        r = json.loads(p.read_bytes())
        r["results"]["history_contracts"]["exit"] = 1
        p.write_text(json.dumps(r))
        with self.assertRaises(ValueError):
            audit(self.d)


class LedgerDigest(unittest.TestCase):
    def test_compressed_digest(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/"trials.jsonl"
            raw = b'{"ok":true}\n'
            gz = path.with_suffix(".jsonl.gz")
            gz.write_bytes(gzip.compress(raw))
            self.assertEqual(ledger_digest(path), hashlib.sha256(raw).hexdigest())
            path.write_bytes(raw)
            with self.assertRaises(ValueError):
                ledger_digest(path)
