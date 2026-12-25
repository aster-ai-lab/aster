import unittest
from protocol_breakdown import category


class Attribution(unittest.TestCase):
    def test_cache_isolation(self):
        row = dict(case="write", ok=False, exit=0, events=4, wire_valid=True, replay=True, complete=True,
                   answer=True, usage=False, provider=True, cursor_valid=True, patch=True,
                   requests=[dict(input_tokens=120, output_tokens=14, cached_tokens=None)])
        self.assertEqual(category(row, True), "cache_split_only")
        for key in ("answer", "cursor_valid", "patch", "provider", "wire_valid", "replay", "complete"):
            self.assertEqual(category(row | {key:False}, True), "other_failure")
        for change in (dict(case="cancel",executing=True), dict(case="collision"), dict(case="render"),
                       dict(case="moli"), dict(invalid_output=True), dict(requests=[]),
                       dict(requests=[dict(input_tokens=120, output_tokens=None)])):
            self.assertEqual(category(row | change, True), "other_failure")
