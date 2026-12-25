import unittest

import kimi
from endurance_audit import summarize


class InterruptedEndurance(unittest.TestCase):
    def setUp(self):
        call = dict(model=kimi.MODEL, returned_model=kimi.MODEL, status=200, finish="stop",
                    stream=True, has_prompt=True, input_tokens=8, cached_tokens=5, output_tokens=2)
        self.rows = [dict(arm=arm, tick=0, elapsed_ms=1000, health_ms=1, rss_bytes=32, ok=True,
                          turn=dict(live_confirmed=True, correct=True, requests=[call])) for arm in "AB"]

    def test_partial_pass_cannot_certify_duration(self):
        report = summarize(self.rows, 120)
        self.assertFalse(report["duration_passed"] or report["completed"] or report["release_eligible"])
        self.assertEqual(report["arms"]["B"]["observed_tokens"]["measured"],
                         dict(uncached_input=3, cached_input=5, output=2))
        self.assertEqual(report["expected_samples"], 6)

    def test_reject_missing_samples_and_model_drift(self):
        with self.assertRaises(ValueError):
            summarize(self.rows[1:], 120)
        self.rows[0]["turn"]["requests"][0]["returned_model"] = "other"
        with self.assertRaises(ValueError):
            summarize(self.rows, 120)

    def test_preserve_failures(self):
        self.rows[0]["turn"]["correct"] = False
        with self.assertRaises(ValueError):
            summarize(self.rows, 120)
        self.rows[0]["ok"] = False
        self.assertEqual(summarize(self.rows, 120)["arms"]["A"]["live_passed"], 0)
