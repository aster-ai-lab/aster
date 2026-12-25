"""Offline invariants for the Kimi A/B meter, independent of user settings."""
import copy
import io
import json
from pathlib import Path
import random
import threading
import time
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest

import kimi
import paired_report as report
from paired_tasks import tasks, fingerprint, grade
from paired_run import matrix
from replay import final_usage
from toolchain import sha


class MeasurementRules(unittest.TestCase):
    def test_session_meter_requires_complete_receipts_and_preserves_unknown_cache(self):
        from feature_report import verify_persisted_usage
        calls = [dict(input_tokens=15, output_tokens=4), dict(input_tokens=3, output_tokens=3)]
        saved = dict(prompt_tokens=18, completion_tokens=7, total_tokens=25, cache_read_tokens=None)
        verify_persisted_usage(saved, calls)
        for key in saved:
            with self.assertRaises(ValueError):
                verify_persisted_usage(saved | {key: 6}, calls)
        with self.assertRaises(ValueError):
            verify_persisted_usage(saved, calls + [dict(status=503)])
        calls[0]["cached_tokens"] = 6
        with self.assertRaises(ValueError):
            verify_persisted_usage(saved, calls)
        verify_persisted_usage(saved | {"cache_read_tokens":6}, calls)

    def test_reloaded_cost_counts_foreground_and_background_separately(self):
        from live_features import settled_usage
        first = dict(status=200, returned_model=kimi.MODEL, stream=True, input_tokens=23,
                     cached_tokens=10, output_tokens=7)
        memory = dict(status=200, returned_model=kimi.MODEL, stream=False, input_tokens=11,
                      cached_tokens=11, output_tokens=5)
        foreground = dict(modelCalls=1, inputTokens=23, cachedReadTokens=10, outputTokens=7)
        meter = SimpleNamespace(lock=threading.Lock(), rows=[first, memory])
        self.assertEqual(dict(modelCalls=2, inputTokens=34, cachedReadTokens=21, outputTokens=12, unsplitInput=0),
                         settled_usage(meter, foreground))
        meter.rows = [first, {k:v for k, v in memory.items() if k != "cached_tokens"}]
        self.assertEqual(11, settled_usage(meter, foreground)["unsplitInput"])
        for bad in [[first], [memory], [first, memory | dict(model_changed=True)],
                    [first, memory | dict(status=429)], [first, memory | dict(input_tokens=None)],
                    [first | dict(output_tokens=6), memory], [first, memory | dict(cached_tokens=40)]]:
            meter.rows = bad
            with self.assertRaises(ValueError):
                settled_usage(meter, foreground)

    def test_only_session_scoped_usage_can_follow_reply(self):
        message = dict(jsonrpc="2.0", method="_aster/session_notification",
                       params=dict(sessionId="active", _meta={}, update=dict(sessionUpdate="model_info", sessionTotalTokens=7)))
        self.assertEqual(7, final_usage(json.dumps(message), "active"))
        for packet in (message | dict(id=4), message | dict(method="other"),
                       message | dict(params=message["params"] | dict(sessionId="elsewhere")),
                       message | dict(params=message["params"] | dict(update=dict(sessionUpdate="agent_message_chunk")))):
            with self.assertRaises(ValueError):
                final_usage(json.dumps(packet), "active")
        for count in (False, -1, 0.5, "5"):
            message["params"]["update"]["sessionTotalTokens"] = count
            with self.assertRaises(ValueError):
                final_usage(json.dumps(message), "active")

    def test_split_ambiguity_is_bounded_without_fabricated_cache_hits(self):
        baseline = report.token_ledger([dict(input_tokens=80, cached_tokens=30, output_tokens=10),
                                        dict(input_tokens=20, output_tokens=7)])
        candidate = report.token_ledger([dict(input_tokens=50, cached_tokens=10, output_tokens=7),
                                         dict(input_tokens=30, output_tokens=5)])
        self.assertEqual(117, baseline["observed_tokens"])
        self.assertEqual(17, baseline["measured"]["output"])
        self.assertEqual(20, baseline["unsplit_input"])
        upper = report.price_envelope(baseline, candidate)
        self.assertTrue(upper["split_uncertain"])
        self.assertEqual(1.4, upper["upper_B_over_A"])
        for a in range(21):
            for b in range(31):
                worst = max((40 + b) / (50 + a), (40 - b) / (50 - a), 12 / 17)
                self.assertLessEqual(worst, upper["upper_B_over_A"])
        missing = report.token_ledger([dict(input_tokens=10, cached_tokens=0, output_tokens=8), dict(status=400)])
        self.assertIsNone(report.price_envelope(missing, candidate)["upper_B_over_A"])
        self.assertIsNone(report.price_envelope(candidate, missing)["upper_B_over_A"])
        unknown = report.token_ledger([dict(input_tokens=32, output_tokens=5)])
        self.assertEqual("unbounded", report.price_envelope(unknown, candidate)["status"])
        with self.assertRaises(ValueError):
            report.token_ledger([dict(input_tokens=10, cached_tokens=11)])

    def test_disconnected_client_still_counts_final_usage(self):
        class Disconnected:
            def write(self, raw):
                raise BrokenPipeError()

        handler = kimi.Handler.__new__(kimi.Handler)
        body = (b'data: {"choices":[{"finish_reason":"stop"}]}\n\n'
                b'data: {"usage":{"prompt_tokens":17,"completion_tokens":6,'
                b'"prompt_tokens_details":{"cached_tokens":4}}}\n\ndata: [DONE]\n\n')
        for stream, disconnected in ((io.BytesIO(), False), (Disconnected(), True)):
            handler.wfile = stream
            row = {}
            handler.forward(io.BytesIO(body), "text/event-stream", row, time.monotonic_ns())
            self.assertEqual(bool(row.get("disconnected")), disconnected)
            self.assertEqual(bool(row.get("sent_finish")), not disconnected)
            self.assertEqual(bool(row.get("sent_usage")), not disconnected)
            self.assertEqual(row.get("failed_write_at"), "body" if disconnected else None)
            self.assertEqual(row["response_sha256"], kimi.digest(body))
            self.assertEqual(row["response_bytes"], len(body))
            self.assertEqual(row["finish"], "stop")
            self.assertEqual(report.units([row]), dict(counted=dict(uncached_input=13, cached_input=4, output=6),
                                                       missing_requests=0))
            if not disconnected:
                self.assertTrue(stream.getvalue().endswith(b"0\r\n\r\n"))
                self.assertEqual(b"".join(stream.getvalue().split(b"\r\n")[1::2]), body)

    def test_visible_text_proof_ignores_thoughts_and_other_choices(self):
        handler = kimi.Handler.__new__(kimi.Handler)
        handler.wfile = io.BytesIO()
        chunks = [
            {"choices": [{"index": 0, "delta": {"reasoning_content": "private"}}]},
            {"choices": [{"index": 1, "delta": {"content": "ignored"}},
                         {"index": 0, "delta": {"content": "alpha "}}]},
            {"choices": [{"index": 0, "delta": {"content": "乙"}, "finish_reason": "stop"}]},
        ]
        body = b"".join(b"data: " + json.dumps(c).encode() + b"\n\n" for c in chunks)
        row = {}
        handler.forward(io.BytesIO(body), "text/event-stream", row, time.monotonic_ns())
        self.assertEqual(row["visible_sha256"], kimi.digest("alpha 乙".encode()))
        self.assertNotIn("alpha", json.dumps(row))
        self.assertNotIn("private", json.dumps(row))
        self.assertEqual(row["response_sha256"], kimi.digest(body))

    def test_partial_write_does_not_hide_provider_trailer(self):
        class Cut(io.BytesIO):
            def write(self, raw):
                if b"usage" in raw:
                    raise BrokenPipeError()
                return super().write(raw)

        handler = kimi.Handler.__new__(kimi.Handler)
        handler.wfile = Cut()
        body = (b'data: {"choices":[{"finish_reason":"stop"}]}\n\n'
                b'data: {"usage":{"prompt_tokens":8,"completion_tokens":5}}\n\n')
        row = {}
        handler.forward(io.BytesIO(body), "text/event-stream", row, time.monotonic_ns())
        self.assertEqual(row["failed_write_at"], "after_finish")
        self.assertEqual(row["response_sha256"], kimi.digest(body))
        self.assertEqual(row["output_tokens"], 5)
        self.assertTrue(row["sent_finish"])
        self.assertFalse(row.get("sent_usage"))

    def test_nonnegative_price_envelope(self):
        def measured(n):
            x, y, z = n
            return report.units([dict(input_tokens=x + y, cached_tokens=y, output_tokens=z)])

        rng = random.Random(34)
        for _ in range(1000):
            a, b, prices = [[rng.randrange(1, 10000) for _ in range(3)] for _ in range(3)]
            upper = report.cost_bound(measured(a), measured(b))
            self.assertEqual("finite", upper["status"])
            self.assertEqual(max(y / x for x, y in zip(a, b)), upper["upper_B_over_A"])
            cost_a, cost_b = [sum(n * p for n, p in zip(side, prices)) for side in (a, b)]
            self.assertLessEqual(cost_b / cost_a, upper["upper_B_over_A"])
        a = measured((1, 0, 1))
        self.assertEqual("unbounded", report.cost_bound(a, measured((1, 1, 1)))["status"])
        self.assertEqual("zero_baseline", report.cost_bound(measured((0, 0, 0)), a)["status"])
        self.assertEqual(1, report.cost_bound(a, a)["upper_B_over_A"])

    def test_missing_usage_is_not_a_zero(self):
        for values in ({}, dict(input_tokens=1, output_tokens=1),
                       dict(input_tokens=1, cached_tokens=2, output_tokens=1),
                       dict(input_tokens=1, cached_tokens=-1, output_tokens=3),
                       dict(input_tokens=2, cached_tokens=True, output_tokens=3)):
            usage = report.units([values])
            self.assertEqual(1, usage["missing_requests"])
            self.assertIsNone(report.cost_bound(usage, usage)["upper_B_over_A"])

    def test_model_reassignment_cannot_be_masked_by_last_chunk(self):
        receipt = {}
        kimi.observe(dict(model="other"), receipt)
        kimi.observe(dict(model=kimi.MODEL, choices=[dict(finish_reason="stop")]), receipt)
        self.assertTrue(receipt["model_changed"])
        self.assertFalse(report.provider_evidence(dict(selected_model=kimi.SELECTED, requests=[
            dict(receipt, model=kimi.MODEL, has_prompt=True, stream=True, status=200)])))

    def test_distribution_cutoffs(self):
        for count, field in ((30, "p50"), (200, "p95"), (1000, "p99")):
            self.assertIsNone(report.distribution(range(count - 1))[field])
            self.assertIsNotNone(report.distribution(range(count))[field])
        self.assertEqual(989, report.distribution(range(1000))["p99"])
        self.assertEqual(1, report.distribution([True, None, float("nan"), 1])["n"])

    def test_task_cluster_bootstrap(self):
        trial = report.task_bootstrap({"t1": [-1, 1, 0], "t2": [1, -1, 0]}, 42)
        self.assertEqual(2, trial["tasks"])
        self.assertEqual([0, 0], trial["ci95_pp"])
        self.assertEqual("task", trial["unit"])

    def test_randomized_balance_and_arm_blind_oracle(self):
        suite = tasks()
        order = list(matrix(suite, 3, 20261222))
        self.assertEqual(600, len(order))
        self.assertEqual(600, len({(task["id"], r) for task, r, *_ in order}))
        self.assertEqual(300, sum(which == "AB" for _, _, which, _ in order))
        self.assertEqual(order, list(matrix(suite, 3, 20261222)))
        for task in suite:
            self.assertTrue(grade(task, task["acceptable"][0], True)["correct"])
            self.assertFalse(grade(task, "wrong-answer-with-extra-commentary", True)["correct"])
            if task["files"]:
                self.assertFalse(grade(task, task["acceptable"][0], False)["correct"])


class ReportValidation(unittest.TestCase):
    def setUp(self):
        # Synthetic receipts confined to a temporary unittest directory.
        td = TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.root = Path(td.name)
        suite = tasks()[:2]
        manifest = dict(arms={k: dict(binary_sha256=k * 64) for k in "AB"},
                        dataset=fingerprint(), selected=[t["id"] for t in suite], repeats=1, seed=1,
                        expected_rows=4, model=dict(provider=kimi.PROVIDER, id=kimi.MODEL, identifier=kimi.SELECTED,
                        endpoint_sha256="0" * 64, mechanism="live_https_streaming_meter",
                        tls_verification=True, request_body="unaltered", source="~/.aster/config.acl"))
        self.write("manifest.json", manifest)
        self.write("tasks.json", suite)
        self.rows = []
        for task, repeat, order, key in matrix(suite, 1, 1):
            for i, arm in enumerate(order):
                answer = task["acceptable"][0]
                call = dict(model=kimi.MODEL, returned_model=kimi.MODEL, status=200, stream=True, finish="stop",
                            has_prompt=True, input_tokens=11, output_tokens=3, cached_tokens=2, request_sha256="e"*64)
                self.rows.append(dict(order=i, pair_key=key, arm=arm, repeat=repeat, task=task["id"],
                                      category=task["category"], requests=[call], selected_model=kimi.SELECTED,
                                      attempts=1, input_tokens=11, output_tokens=3, cache_tokens=2, tokens=14,
                                      read_ok=False, provider_ok=True, correlated=True, extra_frames=0, exit=0,
                                      stop="end_turn", answer=answer, answer_bytes=len(answer.encode()), auxiliary=0,
                                      completed=True, passed=True, wall_ms=10, **grade(task, answer, False)))
        self.seal(self.rows)

    def write(self, name, data):
        (self.root / name).write_text(json.dumps(data))

    def seal(self, rows):
        (self.root / "trials.jsonl").write_text("".join(json.dumps(r)+"\n" for r in rows))
        self.write("sealed.json", dict(count=len(rows), trials=sha(self.root / "trials.jsonl"),
                                       tasks=sha(self.root / "tasks.json"), manifest=sha(self.root / "manifest.json")))

    def test_invalid_rows_and_corrupt_seal(self):
        for key, value in [("order", 5), ("selected_model", "unexpected"), ("tokens", 123),
                           ("completed", False), ("passed", False), ("read_ok", True), ("wall_ms", -2)]:
            rows = copy.deepcopy(self.rows)
            rows[0][key] = value
            self.seal(rows)
            with self.assertRaises(ValueError, msg=key):
                report.verify(self.root)
        for rows in (self.rows[1:], self.rows[::-1], self.rows + self.rows[:1]):
            self.seal(rows)
            with self.assertRaises(ValueError):
                report.verify(self.root)
        self.seal(self.rows)
        self.write("tasks.json", [])
        with self.assertRaisesRegex(ValueError, "Corrupt evidence"):
            report.verify(self.root)

    def test_receipts_not_sufficient_for_promotion(self):
        spec, pairs = report.verify(self.root)
        result = report.compare(spec, pairs, self.root)
        self.assertFalse(result["release_eligible"])
        self.assertFalse(result["live_gates_passed"])
        self.assertTrue(result["gates"]["live_model"])
        self.assertIsNone(result["gates"]["cost"])
        self.assertIsNone(result["gates"]["peak_rss_bytes_mean"])
        self.assertEqual(dict(uncached_input=18, cached_input=4, output=6), result["A"]["cost_classes"]["counted"])

    def test_acp_usage_excludes_suggestions_but_cost_includes_them(self):
        row = self.rows[0]
        row["usage"] = dict(inputTokens=11, outputTokens=3, cachedReadTokens=2, totalTokens=14, modelCalls=1)
        row["requests"].append(dict(row["requests"][0], stream=False))
        self.assertEqual("match", report.reconciled(row))
        self.assertEqual(28, sum(report.units(row["requests"])["counted"].values()))
        row["usage"]["cachedReadTokens"] = 0
        self.assertEqual("mismatch", report.reconciled(row))
