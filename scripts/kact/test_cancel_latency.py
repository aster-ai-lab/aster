import unittest
from cancel_latency import collect, compare


class CancelLatency(unittest.TestCase):
    def test_preserve_pairs_and_zero(self):
        rows = [dict(arm=a, case=i, action="cancel", cancel_ms=i + int(a=="B"))
                for i in range(32) for a in "AB"]
        blocks = collect(rows, 16)
        self.assertEqual(len(blocks), 2)
        result = compare(sum(blocks, []))
        self.assertEqual(result["paired_delta_ms"]["p50"], 1)
        self.assertEqual(result["B_slower"], 32)
        self.assertIsNone(result["A"]["p95"])
        for bad in [rows[:-1], rows + [rows[-1]], rows[:-1]+[dict(rows[-1],cancel_ms=None)],
                    rows[:-1]+[dict(rows[-1],action="finish")], rows[:-1]+[dict(rows[-1],cancel_ms=-1)]]:
            with self.assertRaises(ValueError):
                collect(bad,16)
