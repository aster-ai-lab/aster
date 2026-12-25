"""Negative tests for paired client evidence. No network or user configuration."""
from copy import deepcopy
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import kimi
import client_report
from client_trials import cases, schedule
from live_cli import answer_digests
from paired_report import units
from paired_tasks import fingerprint
from toolchain import sha


@unittest.skipUnless(os.name == "posix", "POSIX PTY")
class TerminalEvidence(unittest.TestCase):
    def test_echo_suggestion_and_stale_frame_cannot_pass(self):
        from live_tui import visible_answer
        valid = ["❯ query", "", "  4 ", "Worked for 1s"]
        self.assertTrue(visible_answer(valid, "4"))
        for rows in [valid[:1], ["❯ 4", "Worked for 4s"], ["4", "Worked for 1s"],
                     valid + ["5", "Worked for 2s"], ["❯ query", "14", "Worked for 1s"]]:
            self.assertFalse(visible_answer(rows, "4"))

    def test_exact_prompt_cut_and_per_inference_receipts(self):
        from live_tui import observation
        facts = [dict(type="user.message", seq=1, payload=dict(text="test")),
                 dict(type="model.turn", seq=2, payload=dict(kind="text", text="out", prompt_tokens=19)),
                 dict(type="turn.complete", seq=3, payload=dict(terminal="narrative", log_cut=dict(seq=2)))]
        self.assertEqual(observation(facts, "test"), ("out", [], [19]))
        for index, update in [(0, dict(text="other")), (1, dict(prompt_tokens=None)),
                              (1, dict(prompt_tokens=True)), (1, dict(text="a\nb")),
                              (2, dict(log_cut=dict(seq=1))), (2, dict(forced_stop="timeout"))]:
            invalid = deepcopy(facts)
            invalid[index]["payload"].update(update)
            with self.assertRaises(ValueError):
                observation(invalid, "test")
        for invalid in (facts + facts, [facts[1], facts[0], facts[2]], facts[:-1]):
            with self.assertRaises(ValueError):
                observation(invalid, "test")


class PairedClientEvidence(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        suite = cases(["python-01", "python-03"])
        runner = ["client_trials", "paired_tasks", "paired_run", "paired_report", "kimi", "live_cli", "live_tui"]
        model = dict(identifier=kimi.SELECTED, id=kimi.MODEL, provider=kimi.PROVIDER, source="~/.aster/config.acl",
                     mechanism="live_https_streaming_meter", request_body="unaltered", tls_verification=True,
                     endpoint_sha256="e"*64)
        setup = dict(size=[40, 120], viewport="f"*64, viewport_source="a"*64)
        self.spec = dict(schema="aster.k.paired-client.v2", model=model, client="tui", dataset=fingerprint(),
                         expected_rows=4, selected=[t["id"] for t in suite], seed=5, setup=setup,
                         runner={p+".py": "0"*64 for p in runner}, release_eligible=False,
                         arms={arm: dict(acp_sha256=arm.lower()*64, build_id=arm, client_sha256="1"*64)
                               for arm in "AB"})
        self.rows = []
        for pair in schedule(suite, 5):
            call = dict(request_sha256="f"*64, model=kimi.MODEL, returned_model=kimi.MODEL,
                        input_tokens=9, cached_tokens=3, output_tokens=4,
                        has_prompt=True, stream=True, status=200, finish="stop")
            answer = next(t["acceptable"][0] for t in suite if t["id"] == pair["task"])
            self.rows.append(dict(**pair, **answer_digests(answer), ok=True, correct=True, child_verified=True,
                                  elapsed_ms=8, visible_ms=3, rendered_sha256="8"*64, requires_read=False,
                                  read_sources=0, exit=0, terminal_bytes=120, rows=40, columns=120, http_failures=0,
                                  requests=[call], cost_classes=units([call]), fact_prompt_tokens=[9]))

    def seal(self, spec, rows):
        manifest = self.root / "manifest.json"
        lines = self.root / "trials.jsonl"
        manifest.write_text(json.dumps(spec))
        lines.write_text("".join(json.dumps(row) + "\n" for row in rows))
        (self.root / "sealed.json").write_text(json.dumps(
            dict(count=len(rows), manifest=sha(manifest), trials=sha(lines))))

    def test_consistent_data_has_no_release_authority(self):
        self.seal(self.spec, self.rows)
        report = client_report.analyze(self.root)
        self.assertFalse(report["release_eligible"])
        self.assertFalse(report["enough_cases"])
        self.assertEqual(report["paired_counts"], {"both": 2})
        self.assertEqual(report["cost"]["all_usage"]["upper_B_over_A"], 1)
        (self.root / "trials.jsonl").write_text("")
        with self.assertRaises(ValueError):
            client_report.verified(self.root)

    def test_markdown_is_not_an_exact_display_pass(self):
        source, visible = "&amp;", "&"
        raw, display = answer_digests(source), answer_digests(visible)
        task = dict(category="literal", acceptable=[source], files=[])
        row = dict(**display, source_sha256=raw["answer_sha256"], source_compact_sha256=raw["compact_sha256"],
                   source_raw_sha256=raw["answer_sha256"], rendered_sha256=display["answer_sha256"],
                   task="literal", source_matches_display=False, rendered_as_list=False, correct=False,
                   source_correct=True, ok=False, failure="wrong_visible_answer", requests=[])
        client_report.verify_source(row, task)
        summary = client_report.summarize([row])
        self.assertEqual(summary["passed"], 0)
        self.assertEqual(summary["only_source_correct"], ["literal"])
        for key, value in (("source_correct", False), ("correct", True), ("source_matches_display", True),
                           ("source_sha256", "a" * 64), ("rendered_as_list", 1)):
            with self.subTest(key=key), self.assertRaises(ValueError):
                client_report.verify_source(row | {key: value}, task)
        with self.assertRaises(ValueError):
            client_report.verify_source(dict(ok=True), task)
        with self.assertRaises(ValueError):
            client_report.verify_source(row | {"tool_kind": {}}, task | {"files": ["file"]})

    def test_compact_grade_and_source_hash_have_distinct_roles(self):
        raw = answer_digests("O( n )")
        task = dict(category="complexity", acceptable=["O(n)"], files=[])
        row = dict(**raw, source_sha256=raw["answer_sha256"], source_compact_sha256=raw["compact_sha256"],
                   source_raw_sha256=raw["answer_sha256"], rendered_sha256=raw["answer_sha256"],
                   source_matches_display=True, rendered_as_list=False, correct=True, source_correct=True, ok=True)
        client_report.verify_source(row, task)
        with self.assertRaises(ValueError):
            client_report.verify_source(row | {"source_compact_sha256": row["source_sha256"]}, task)

    def test_resealed_rows_must_still_match_independent_inputs(self):
        for key, bad in (("position", 1), ("fact_prompt_tokens", [10]), ("answer_sha256", "0"*64),
                         ("child_verified", 1), ("rendered_sha256", "yes"), ("requires_read", True),
                         ("visible_ms", 12), ("cost_classes", {}), ("failure", "error"), ("rows", 50)):
            rows = deepcopy(self.rows)
            rows[0][key] = bad
            self.seal(self.spec, rows)
            with self.subTest(key=key), self.assertRaises(ValueError):
                client_report.verified(self.root)
        for rows in [self.rows[1:], [self.rows[1]] + self.rows[1:]]:
            self.seal(self.spec, rows)
            with self.assertRaises(ValueError):
                client_report.verified(self.root)

    def test_wrong_provider_or_missing_live_usage_fails(self):
        for target, key, bad in [("model", "provider", "other"), ("model", "tls_verification", False),
                                 ("model", "request_body", "modified"), ("request", "returned_model", "other"),
                                 ("request", "stream", False), ("request", "cached_tokens", 10),
                                 ("request", "input_tokens", None), ("request", "has_prompt", False)]:
            spec, rows = deepcopy(self.spec), deepcopy(self.rows)
            mapping = spec["model"] if target == "model" else rows[0]["requests"][0]
            mapping[key] = bad
            self.seal(spec, rows)
            with self.subTest(key=key), self.assertRaises(ValueError):
                client_report.verified(self.root)


if __name__ == "__main__":
    unittest.main()
