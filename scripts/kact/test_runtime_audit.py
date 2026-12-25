"""Reject a re-sealed invalid live answer, platform or usage record."""
import json
from pathlib import Path
import shutil
import tempfile
from unittest import TestCase

from runtime_audit import audit
from toolchain import sha


class RuntimeAudit(TestCase):
    def test_export_keeps_platform_and_live_evidence_bound(self):
        source = Path(__file__).resolve().parents[2] / "docs/evidence/code/2026-12-23-aster-k/B25-platforms/linux-arm64"
        self.assertEqual(audit(source)["passed"], 3)
        for change in ("answer_sha256", "read_ok", "translated", "usage"):
            with self.subTest(field=change), tempfile.TemporaryDirectory() as temp:
                export = shutil.copytree(source, Path(temp) / "run")
                file = export / "report.json"
                report = json.loads(file.read_bytes())
                if change == "translated":
                    manifest = export / "manifest.json"
                    spec = json.loads(manifest.read_bytes())
                    spec["translated"] = not spec["translated"]
                    manifest.write_text(json.dumps(spec))
                    report["manifest"] = sha(manifest)
                else:
                    trials = export / "trials.jsonl"
                    rows = [json.loads(line) for line in trials.read_bytes().splitlines()]
                    read = next(row for row in rows if row["requires_read"])
                    if change == "usage":
                        read["usage"]["totalTokens"] += 1
                    else:
                        read[change] = False if change == "read_ok" else "0"*64
                    trials.write_text("".join(json.dumps(r)+"\n" for r in rows))
                    report["trials"] = sha(trials)
                file.write_text(json.dumps(report))
                with self.assertRaises(ValueError):
                    audit(export)

    def test_declared_sample_count_must_match_retained_tasks(self):
        source = Path(__file__).resolve().parents[2] / "docs/evidence/code/2026-12-23-aster-k/B25-platforms/linux-arm64"
        with tempfile.TemporaryDirectory() as temp:
            export = shutil.copytree(source, Path(temp) / "run")
            path = export / "report.json"
            report = json.loads(path.read_bytes())
            report["total"] += 1
            path.write_text(json.dumps(report))
            with self.assertRaises(ValueError):
                audit(export)

    def test_runtime_persists_a_portable_build_record(self):
        from linux_runtime import portable_build
        raw = b'{"k":{"path":"/private/run","sha256":"binary"}}'
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "build.json"
            path.write_bytes(raw)
            self.assertEqual(portable_build(raw), {
                "k": {"sha256": "binary"}, "original_report_sha256": sha(path)})
