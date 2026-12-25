import unittest
from sdk_meter import matches


class MiddlewareTests(unittest.TestCase):
    def setUp(self):
        calls = [dict(input_tokens=10, output_tokens=2, stream=stream)
                 for stream in (True, True, False, True, False)]
        calls[0]["cached_tokens"] = 6
        calls[1]["cached_tokens"] = 0
        self.row = dict(requests=calls, observations=dict(provider_calls=3, usage_recorded=3,
            meter_input=30, meter_output=6, meter_cached=6, meter_written=0, meter_reads=2, meter_writes=0))

    def test_session_boundary(self):
        self.row["requests"][-1]["input_tokens"] = 100
        self.assertTrue(matches(self.row))
        self.row["requests"][2]["stream"] = True
        self.assertFalse(matches(self.row))

    def test_missing_is_distinct_from_zero(self):
        self.assertTrue(matches(self.row))
        del self.row["requests"][1]["cached_tokens"]
        self.assertFalse(matches(self.row))
        self.row["observations"]["meter_reads"] = 1
        self.assertTrue(matches(self.row))

    def test_corruption(self):
        for key, bad in (("meter_input", 31), ("meter_cached", 4), ("meter_written", False),
                         ("meter_writes", 1), ("provider_calls", 4), ("usage_recorded", 1)):
            with self.subTest(key=key):
                self.assertFalse(matches(dict(self.row, observations={**self.row["observations"], key:bad})))
        for bad in (None, True, -1, 11):
            self.row["requests"][1]["cached_tokens"] = bad
            self.assertFalse(matches(self.row))
