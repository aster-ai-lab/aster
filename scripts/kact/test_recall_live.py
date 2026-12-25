from unittest import TestCase
from recall_live import verify_single, summarize


class Recall(TestCase):
    def test_no_duplicate_or_replacement(self):
        verify_single(dict(total=1, items=[dict(id="a")]), "a")
        for ids in ([], ["b"], ["a","a"], ["a","b"]):
            with self.assertRaises(ValueError):
                verify_single(dict(total=len(ids),items=[dict(id=k) for k in ids]), "a")
        with self.assertRaises(ValueError):
            verify_single(dict(total=2, items=[dict(id="a")]), "a")

    def test_cost_includes_failed_trials_and_uncertain_usage(self):
        calls = [dict(cached_tokens=1,input_tokens=4,output_tokens=2)]
        rows = [dict(arm=a,ok=a=="A",requests=list(calls)) for a in ("A","B")]
        report = summarize(rows)
        self.assertEqual(report["passed"], {"A":1,"B":0})
        self.assertEqual(report["cost"]["upper_B_over_A"], 1)
        rows[1]["requests"].append({})
        self.assertIsNone(summarize(rows)["cost"]["upper_B_over_A"])
