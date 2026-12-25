import unittest
from sdk_receipts import classify, summarize


class Receipts(unittest.TestCase):
    complete = dict(status=200, input_tokens=5, output_tokens=2, cached_tokens=0,
                    sent_finish=True, sent_usage=True, request_sha256="x")

    def test_write_and_meter_are_independent(self):
        closed = dict(self.complete, disconnected=True, sent_usage=False)
        self.assertEqual(classify(closed), ("complete","disconnected_before_complete_write"))
        self.assertEqual(classify(dict(self.complete, disconnected=True)), ("complete","written"))
        self.assertEqual(classify(dict(self.complete, cached_tokens=None)), ("unsplit","written"))
        for invalid in (True, 6, -1):
            self.assertEqual(classify(dict(self.complete, cached_tokens=invalid))[0], "invalid_split")

    def test_retry_does_not_erase_missing_totals(self):
        for digest, repeated in (("x",True), ("y",False), (None,False)):
            failed = dict(request_sha256=digest, error="ConnectionResetError")
            stats = summarize([dict(case="context", repeat=3, requests=[failed,self.complete])])
            self.assertEqual(stats["calls"], 2)
            self.assertEqual(stats["usage"], dict(missing_totals=1, complete=1))
            self.assertEqual(stats["gaps"][0]["later_identical_write"], repeated)
