import unittest
from memory_benchmark import aggregate


class MemoryBenchmark(unittest.TestCase):
    def test_pool_elapsed_time_and_check_alignment(self):
        rows = {a:[dict(query="tree", expected="one", ids=["one"], rank=1, limit=1, ns=t)]
                for a,t in zip("AB",(100,200))}
        stats = aggregate([rows]*4)
        self.assertEqual(stats["throughput_B_over_A"], .5)
        self.assertEqual(stats["A"]["queries"],4)
        self.assertFalse(stats["throughput_pass"])
        self.assertIsNone(stats["A"]["latency_ms"]["p95"])
        for field, value in [("ids",[]),("query","elm"),("rank",None),("ns",0),("limit",3)]:
            with self.assertRaises(ValueError):
                aggregate([rows]*3 + [dict(rows,B=[dict(rows["B"][0],**{field:value})])])
