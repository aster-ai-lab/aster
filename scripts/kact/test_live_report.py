"""Offline checks for redaction, completeness and identity-bound live evidence."""
import csv
from copy import deepcopy
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import audit_export
import live_report as report


class ExportRules(unittest.TestCase):
    def request(self, **fields):
        return dict(model=report.MODEL, returned_model=report.MODEL, status=200,
                    stream=True, input_tokens=30, cached_tokens=20, output_tokens=4,
                    reasoning_tokens=2, authorization="secret", content="private") | fields

    def test_complete_samples_only_and_no_reasoning_double_count(self):
        trial, calls = report.point("primary", "sample", dict(
            arm="B", passed=True, repeat=2, requests=[self.request()],
            prompt="private", tools=["read"], wall_ms=300, ttft_ms=70))
        self.assertEqual((10, 20, 4, 34), tuple(trial[k] for k in
            ("uncached_input", "cached_input", "output", "observed_tokens")))
        self.assertEqual(10, calls[0]["uncached_tokens"])
        self.assertTrue(calls[0]["usage_complete"] and calls[0]["split_available"])
        with TemporaryDirectory() as directory:
            for name, rows in (("trials", [trial]), ("requests", calls)):
                target = Path(directory)/name
                self.assertEqual(64, len(report.write_csv(target, rows)))
                self.assertNotRegex(target.read_text(), "private|secret|authorization|content")
                self.assertEqual(1, len(list(csv.DictReader(target.read_text().splitlines()))))
                with self.assertRaises(FileExistsError):
                    report.write_csv(target, rows)

    def test_unmeasured_request_is_not_free(self):
        rows, requests = [], []
        for arm in "AB":
            payload = [self.request(cached_tokens=None)]
            if arm == "B":
                payload.append(dict(error="provider_http", status=400, model=report.MODEL))
            row, calls = report.point("native-tui", "case", dict(arm=arm, passed=True, requests=payload))
            rows.append(row)
            requests.extend(calls)
        result = report.summary("native-tui", rows, requests)
        self.assertEqual("missing_totals", result["price_envelope"]["status"])
        self.assertIsNone(result["price_envelope"]["upper_B_over_A"])
        self.assertEqual(30, rows[0]["unsplit_input"])
        self.assertTrue(rows[0]["usage_complete"])
        self.assertFalse(rows[1]["usage_complete"])
        self.assertTrue(all(c["uncached_tokens"] is None for c in requests))
        self.assertFalse(requests[2]["confirmed"])
        self.assertEqual(1, result["http"]["B"]["400"])

    def test_export_readback_checks_resealed_usage_pairing_and_columns(self):
        rows, calls = [], []
        for i, arm in enumerate("BA", 1):
            row, req = report.point("features", "name", dict(arm=arm, passed=True, requests=[self.request()]))
            rows.append(row | dict(position=i))
            calls.extend(req)
        data = dict(schema="aster.k.live-evidence.v1", release_eligible=False, model=report.SELECTED,
                    arms={k:dict(acp_sha256=k.lower()*64) for k in "AB"}, full_phase_set=False,
                    phases=dict(features=report.summary("features", rows, calls)))

        def save(folder, t, c):
            pins = dict()
            for name, points in (("trials.csv", t), ("requests.csv", c)):
                target = folder/name
                target.unlink(missing_ok=True)
                pins[name] = report.write_csv(target, points)
            (folder/"metrics.json").write_text(json.dumps(data | {"exports": pins}))

        with TemporaryDirectory() as directory:
            folder = Path(directory)
            save(folder, rows, calls)
            self.assertEqual(audit_export.audit(folder), (2, 2))
            for t, c in ((rows[:1], calls), (rows, calls[::-1]+calls), (rows, calls[1:]),
                         ([r | {"position": 1} for r in rows], calls),
                         ([r | {"cpu_ms": 125} for r in rows], calls),
                         (rows, [r | {"input_tokens": 19} for r in calls]),
                         (rows, [r | {"authorization": "bad"} for r in calls]),
                         (rows, [r | {"arm": "B"} for r in calls])):
                save(folder, t, c)
                with self.assertRaises(ValueError):
                    audit_export.audit(folder)

    def test_missing_and_mislabelled_evidence(self):
        for fields in (dict(model_changed=True), dict(returned_model="other"),
                       dict(cached_tokens=31), dict(status=400), dict(input_tokens=-1)):
            with self.assertRaises(ValueError):
                report.point("features", "case", dict(arm="A", passed=True, requests=[self.request(**fields)]))
        for name in ("=FORMULA", "-1", "a\nb", "input,attacker", "https://invalid#key"):
            with self.assertRaises(ValueError):
                report.safe_name(name)
        with self.assertRaises(ValueError):
            report.export(Path("unused"), Path("unused"), ["smoke", "primary"])
        for rows in ([], [dict(sequence="A", case="one", repeat=1, passed=True)]):
            with self.assertRaises(ValueError):
                report.summary("features", rows, [])

    def test_conservative_lower_denominator_never_certifies_incomplete_samples(self):
        measured = report.metrics.token_ledger([self.request()])
        missing = report.metrics.token_ledger([self.request(), {"status": 400}])
        effect = report.conservative_cost(missing, measured)
        self.assertEqual(1.0, effect["upper_B_over_A"])
        self.assertTrue(effect["baseline_is_lower_bound"])
        self.assertFalse(effect["gate_eligible"])
        self.assertIsNone(report.conservative_cost(measured, missing)["upper_B_over_A"])
        self.assertIsNone(report.metrics.price_envelope(missing, measured)["upper_B_over_A"])
        unsplit = report.metrics.token_ledger([self.request(cached_tokens=None)])
        self.assertEqual(3.0, report.conservative_cost(missing, unsplit)["upper_B_over_A"])
        self.assertEqual("unbounded", report.conservative_cost(unsplit, measured)["status"])

    def test_switches_keep_the_actual_sender(self):
        trials, calls = [], []
        for order in ("ABA", "BAB"):
            trial, requests = report.point("switch", "example", dict(arm=order, ok=order=="ABA",
                requests=[self.request(arm=arm) for arm in order]))
            calls.extend(requests)
            trials.append(trial)
        summary = report.summary("switch", trials, calls)
        self.assertEqual({"ABA_only": 1}, summary["counts"])
        self.assertEqual([3, 3], [summary["usage"][arm]["calls"] for arm in "AB"])
        self.assertEqual(1, summary["price_envelope"]["upper_B_over_A"])

    def test_protocol_trace_binds_both_directions_and_read_continuation(self):
        calls = [self.request(request_sha256=a*64, response_sha256=b*64, sent_finish=True, finish=finish)
                 for a,b,finish in (("a","b","tool_calls"), ("c","d","stop"))]
        frames = [dict(request_sha256=c["request_sha256"], response_sha256=c["response_sha256"],
                       editor_sha256="f"*64, displayed_sha256="e"*64, calls=1-i, results=i)
                  for i,c in enumerate(calls)]
        page = dict(requests=calls, transforms=frames)
        report.check_bindings(page, page=True, native=False, reads=True)
        for target, index, key, value in (("requests", 0, "response_sha256", "d"*64),
                                          ("requests", 0, "sent_finish", False),
                                          ("requests", 1, "request_sha256", "a"*64),
                                          ("requests", 1, "finish", "tool_calls"),
                                          ("transforms", 0, "results", 1),
                                          ("transforms", 1, "results", 0),
                                          ("transforms", 1, "displayed_sha256", "-"),
                                          ("transforms", 0, "calls", True)):
            bad = deepcopy(page)
            bad[target][index][key] = value
            with self.subTest(target=target, key=key), self.assertRaises(ValueError):
                report.check_bindings(bad, page=True, native=False, reads=True)
        repeated = deepcopy(page)
        repeated["requests"][1]["request_sha256"] = repeated["transforms"][1]["request_sha256"] = "a"*64
        with self.assertRaises(ValueError):
            report.check_bindings(repeated, page=True, native=False, reads=True)
        native = dict(requests=calls, protocol="glm", transcoded=False, transformations=[
            dict(protocol="glm", native_sha256=t["request_sha256"], upstream_sha256=t["request_sha256"],
                 model_reply_sha256=t["response_sha256"], native_reply_sha256=t["response_sha256"],
                 calls=t["calls"], results=t["results"]) for t in frames])
        report.check_bindings(native, page=False, native=True, reads=True)
        for key, value in (("protocol", "cursor"), ("native_sha256", "f"*64), ("native_reply_sha256", "e"*64)):
            bad = deepcopy(native)
            bad["transformations"][0][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                report.check_bindings(bad, page=False, native=True, reads=True)
        with self.assertRaises(ValueError):
            report.check_bindings(native, page=False, native=False, reads=True)
