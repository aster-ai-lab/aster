import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import tui_perf as perf
from candidate import dump
from tui_qualify import check_perf


def trials():
    rows = list(perf.schedule(2))
    for row in rows:
        is_candidate = row["arm"] == "B"
        row.update(ok=True, requests=2 if is_candidate else 4, partial_seen=is_candidate)
        row.update(dict.fromkeys(perf.METRICS, 5 if is_candidate else 10))
    return rows


def controlled():
    rows = list(perf.schedule(30))
    for row in rows:
        row.update(ok=True, requests=4, requests_sha256="a" * 64, partial_seen=True, stepped=True)
        row.update(dict.fromkeys(perf.METRICS, 10))
    return rows


class PerformanceTrials(unittest.TestCase):
    def test_interleaved_orders_keep_a_to_b_direction(self):
        rows = trials()
        self.assertEqual([(r["pair"], r["side"]) for r in rows],
                         [("AA", 0), ("AA", 1), ("AB", 0), ("AB", 1),
                          ("AB", 1), ("AB", 0), ("AA", 1), ("AA", 0)])
        result = perf.report(rows, 2)
        self.assertEqual(result["launches"], 8)
        aa, ab = result["comparisons"]["AA"], result["comparisons"]["AB"]
        self.assertEqual(aa["metrics"]["key_ms"]["paired_delta"]["mean"], 0)
        self.assertEqual(ab["metrics"]["key_ms"]["paired_delta"]["mean"], -5)
        self.assertEqual(ab["different_request_counts"], 2)
        self.assertEqual(ab["distinct_partial_replies"], 2)
        self.assertTrue(result["diagnostic_only"])
        self.assertIsNone(result["performance_parity"])
        self.assertFalse(result["release_eligible"])

    def test_missing_duplicate_reordered_or_wrong_arm(self):
        rows = trials()
        for bad in (rows[:-1], rows + rows[:1], rows[::-1], [rows[0] | {"arm": "B"}] + rows[1:]):
            with self.assertRaises(ValueError):
                perf.report(bad, 2)

    def test_failure_excludes_whole_pair_and_keeps_denominator(self):
        rows = trials()
        rows[2]["ok"] = rows[4]["ok"] = False
        result = perf.report(rows, 2)
        self.assertEqual(result["failures"], 2)
        self.assertEqual(result["comparisons"]["AA"]["complete"], 2)
        ab = result["comparisons"]["AB"]
        self.assertEqual(ab["missing"], 2)
        self.assertEqual(ab["metrics"]["first_frame_ms"]["left"], {"n": 0})
        self.assertEqual(ab["metrics"]["first_frame_ms"]["right"], {"n": 0})
        self.assertIsNone(ab["metrics"]["first_frame_ms"]["mean_delta_ci95"])

    def test_resampling_preserves_pairs_and_suppresses_small_samples(self):
        pairs = [(i * 100, i * 100 + 1) for i in range(30)]
        small = perf.summarize(pairs[:-1])
        self.assertIsNone(small["mean_delta_ci95"])
        self.assertIsNone(small["paired_delta"]["p50"])
        full = perf.summarize(pairs)
        self.assertEqual(full["mean_delta_ci95"], [1, 1])
        self.assertEqual(full["paired_delta"]["p50"], 1)
        self.assertIsNone(full["paired_delta"]["p95"])
        self.assertIsNone(full["paired_delta"]["p99"])

    @patch.object(perf, "BOOTSTRAPS", 100)
    def test_quantiles_use_the_control_and_preserve_the_tail_sample_floor(self):
        rows = controlled()
        for row in rows:
            if row["side"] == 1:
                row["cpu_ms"] += 2 if row["pair"] == "AA" else 4
                row["key_ms"] += 1
        result = perf.report(rows, 30)["quantiles"]
        self.assertEqual(result["missing"], ["p95", "p99"])
        self.assertEqual(result["metrics"]["cpu_ms"], {
            "p50": dict(aa_noise=2, ab_lower=4, ab_upper=4, outcome="increase")})
        self.assertEqual(result["metrics"]["key_ms"]["p50"]["outcome"], "within_noise")
        rows[0]["requests_sha256"] = "c" * 64
        self.assertFalse(perf.report(rows, 30)["quantiles"]["metrics"])

    @patch.object(perf, "BOOTSTRAPS", 100)
    def test_audit_recomputes_metrics_and_rejects_promoted_diagnostic(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            anchor = root / "anchor"
            anchor.write_bytes(b"observer test")
            rows = controlled()
            trials = root / "trials.jsonl"
            trials.write_text("".join(json.dumps(row) + "\n" for row in rows), encoding="utf-8")
            arms = {"A": "baseline", "B": "candidate"}
            manifest = root / "manifest.json"
            dump(manifest, dict(arms=arms, anchor=perf.sha(anchor), stepped=True, pairs=30,
                                script=perf.sha(Path(perf.__file__)), prompt=perf.PROMPT, size=perf.SIZE,
                                observer_source=perf.sha(perf.ROOT / "k/verification/tui/viewport.rs"),
                                fixture=perf.sha(Path(perf.replay.__file__)), flags=["--fullscreen"],
                                delivery=perf.sha(perf.ROOT / "scripts/kact/tui_visual.py"),
                                quantiles=perf.QUANTILES, noise_rule=perf.NOISE_RULE,
                                bootstrap=dict(seed=perf.SEED, replicates=perf.BOOTSTRAPS)))
            report = perf.report(rows, 30)
            report.update(manifest=perf.sha(manifest), trials=perf.sha(trials), unchanged=True)
            dump(root / "report.json", report)
            self.assertFalse(check_perf(root, arms, anchor))
            report["performance_parity"] = True
            dump(root / "report.json", report)
            with self.assertRaisesRegex(ValueError, "differs from raw"):
                check_perf(root, arms, anchor)

    def test_tree_rss_skips_unrelated_processes_and_includes_descendants(self):
        processes = b"13 12 9\n9 1 999\n12 11 17\n11 1 3\n"
        self.assertEqual(perf.tree_rss(11, processes), dict(processes=3, bytes=29 * 1024))
        for bad in (b"9 1 1\n", b"11 1 0\n", b"11 12 1\n12 11 2\n"):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                perf.tree_rss(11, bad)

    @patch.object(perf, "BOOTSTRAPS", 100)
    def test_control_adjustment_cannot_excuse_an_increase(self):
        rows = controlled()
        for row in rows:
            if row["side"] == 1:
                row["key_ms"] += 7 if row["pair"] == "AA" else 4
                row["cpu_ms"] += 2 if row["pair"] == "AA" else 8
                row["reply_first_ms"] -= 2 if row["pair"] == "AA" else 5
        report = perf.report(rows, 30)
        diagnostic = report["mean_diagnostic"]
        self.assertEqual(diagnostic["status"], "increase")
        self.assertFalse(diagnostic["blockers"])
        metrics = diagnostic["metrics"]
        self.assertEqual(metrics["key_ms"]["outcome"], "inconclusive")
        self.assertEqual(metrics["cpu_ms"]["ab_minus_aa_ci95"], [6, 6])
        self.assertEqual(metrics["cpu_ms"]["outcome"], "increase")
        self.assertEqual(metrics["reply_first_ms"]["ab_minus_aa_mean"], -3)
        self.assertEqual(metrics["reply_first_ms"]["outcome"], "nonpositive")
        self.assertIsNone(report["performance_parity"])
        self.assertFalse(report["release_eligible"])

    @patch.object(perf, "BOOTSTRAPS", 100)
    def test_incomplete_or_mismatched_evidence_blocks_mean_judgment(self):
        for key, value, reason in (
            ("partial_seen", False, "unverified_chunk_boundaries"),
            ("stepped", False, "unverified_chunk_boundaries"),
            ("ok", False, "incomplete_blocks"),
            ("tree_rss_sample_max_bytes", 0, "missing_or_invalid_metric"),
            ("cpu_ms", None, "missing_or_invalid_metric"),
            ("first_frame_ms", float("nan"), "missing_or_invalid_metric"),
            ("release_to_full_ms", -1, "missing_or_invalid_metric"),
            ("requests", 3, "unmatched_workloads"),
            ("requests_sha256", "b" * 64, "unmatched_workloads"),
        ):
            with self.subTest(field=key):
                rows = controlled()
                rows[3][key] = value
                diagnostic = perf.report(rows, 30)["mean_diagnostic"]
                self.assertEqual(diagnostic["status"], "inconclusive")
                self.assertIn(reason, diagnostic["blockers"])
                self.assertFalse(diagnostic["metrics"])
        small = perf.report(controlled()[:116], 29)["mean_diagnostic"]
        self.assertEqual(small["blockers"], ["fewer_than_30_blocks"])
        self.assertEqual(small["status"], "inconclusive")


if __name__ == "__main__":
    unittest.main()
