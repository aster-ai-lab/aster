from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import tui_matrix as matrix


def candidate_probe(target):
    client, agent = matrix.archive.binaries(target)
    stamp = "aster-cli-pair-v1:" + "a" * 40 + ":" + matrix.archive.TARGETS[target]
    values = {name: {"build-id": stamp, "version": version, "help": "b" * 64}
              for name, version in ((client, "aster fixture"), (agent, matrix.ENGINE))}
    runner = dict(native=True, host=target.removesuffix("-musl"), script=matrix.sha(matrix.PROBE))
    return dict(runtime=dict(runner=runner, probes=values), build_id=stamp)


class TuiMatrix(unittest.TestCase):
    def test_empty_run_is_red_for_each_required_target(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(matrix, "source_identity", return_value=({}, "id")):
            out = Path(tmp) / "results"
            result = matrix.matrix(out, {}, {}, {}, False)
            self.assertEqual(matrix.read(out / "report.json"), result)
        self.assertFalse(result["ok"])
        self.assertFalse(result["release_eligible"])
        self.assertEqual(result["passed"], 0)
        self.assertEqual([r["target"] for r in result["rows"]], matrix.SPECIFICATION["targets"])
        for row in result["rows"]:
            for field in ("pair", "archive", "native"):
                self.assertEqual(row[field], "missing")

    def test_target_inventory_rejects_extra_and_duplicate(self):
        for rows in ([("kylin-x64", "x")], [("linux-x64", "x"), ("linux-x64", "y")]):
            with self.assertRaisesRegex(ValueError, "target"):
                matrix.inputs(rows)

    def test_native_evidence_requires_matching_host_and_original_probe(self):
        for target in matrix.REQUIRED:
            matrix.validate_runtime(target, candidate_probe(target), "fixture")
            for change in (dict(native=False), dict(host="foreign"), dict(script="changed"),
                           dict(mode="translated"), dict(mode="container"), dict(mode="wine64-separate")):
                receipt = candidate_probe(target)
                receipt["runtime"]["runner"].update(change)
                with self.subTest(target=target, change=change), self.assertRaisesRegex(ValueError, "native"):
                    matrix.validate_runtime(target, receipt, "fixture")

    def test_rejects_missing_mismatched_and_incomplete_probes(self):
        target = "win32-x64"
        for field in ("build-id", "version", "help"):
            receipt = candidate_probe(target)
            receipt["runtime"]["probes"]["aster.exe"][field] = "different"
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, "outputs"):
                matrix.validate_runtime(target, receipt, "fixture")
        receipt = candidate_probe(target)
        del receipt["runtime"]["probes"]["aster-acp.exe"]
        with self.assertRaisesRegex(ValueError, "outputs"):
            matrix.validate_runtime(target, receipt, "fixture")

    def test_missing_or_invalid_pair_blocks_supplied_archive_and_native_receipt(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            for pair in (None, out):
                row = matrix.assess("linux-arm64", pair, out / "fake.tar.gz", out / "native.json", out, {}, "", False)
                self.assertEqual(row["pair"], "missing" if pair is None else "failed")
                self.assertEqual(row["archive"], "blocked")
                self.assertEqual(row["native"], "blocked")
                self.assertFalse(row["ok"])


if __name__ == "__main__":
    unittest.main()
