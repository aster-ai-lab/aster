from unittest import TestCase
from search_retry import observation


class RetryReceipts(TestCase):
    def test_requires_bounded_seconds_and_matching_failure(self):
        for delay in [None, 0, 17, 86400]:
            engine = dict(shortcut="brave", kind="failure", http_status=429, retry_after_seconds=delay)
            receipt = dict(engine_outcomes=[engine], engine_failures=[dict(engine)])
            result = observation(receipt)
            self.assertEqual(result["seconds"], delay)
            self.assertEqual(result["observed"], delay is not None)
            receipt["engine_failures"][0]["retry_after_seconds"] = 11
            with self.assertRaises(ValueError):
                observation(receipt)

    def test_no_success_credit_or_header_disclosure(self):
        engine = dict(shortcut="brave", kind="success", http_status=200, text="private")
        result = observation(dict(engine_outcomes=[engine]))
        self.assertFalse(result["observed"])
        self.assertNotIn("private", str(result))
        for value in [-1, 86401, True, "17", 1.25]:
            with self.assertRaises(ValueError):
                observation(dict(engine_outcomes=[dict(engine, retry_after_seconds=value)]))
