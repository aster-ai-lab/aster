import unittest
from sdk_diagnostics import reply_evidence, upper, usage


class Diagnostics(unittest.TestCase):
    def test_unknown_cache_is_not_zero(self):
        call = dict(input_tokens=20, cached_tokens=5, output_tokens=8)
        split = usage([call])
        partial = usage([call, dict(input_tokens=10, output_tokens=1)])
        self.assertEqual(partial["known"], dict(uncached_input=15, cached_input=5, output=9))
        self.assertEqual(upper(split, partial), 3)
        self.assertEqual(upper(partial, split), 1)
        self.assertIsNone(upper(usage([dict(call, cached_tokens=0)]), split))
        for invalid in ({}, dict(call, cached_tokens=21), dict(call, output_tokens=True)):
            self.assertIsNone(upper(split, usage([invalid])))

    def test_delivery_and_correctness_are_distinct(self):
        call = dict(stream=True, finish="stop", status=200, visible_sha256="wrong")
        row = dict(case="context", requests=[call, call], expected_sha256="right",
                   first_raw_sha256="wrong", streamed_raw_sha256="wrong", second_raw_sha256="wrong",
                   first_sha256="wrong", second_sha256="wrong")
        self.assertEqual(reply_evidence(row), dict(first_matches_wire=True, resumed_matches_wire=True,
                                                   first_exact=False, resumed_exact=False))
        self.assertFalse(reply_evidence(dict(row, second_raw_sha256="changed"))["resumed_matches_wire"])
        self.assertIsNone(reply_evidence(dict(row, requests=[call])))
