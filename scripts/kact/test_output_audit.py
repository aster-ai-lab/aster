import unittest

from output_audit import paired, totals


def call(out, reasoning):
    return dict(output_tokens=out, reasoning_tokens=reasoning)


class OutputAudit(unittest.TestCase):
    def test_missing_split_preserves_output(self):
        result = totals([call(12, 7), call(4, None), call(None, None)])
        self.assertEqual(result, dict(calls=3, output=16, reasoning=7, other_output=5,
                                      missing_output=1, missing_reasoning=1, unclassified_output=4))

    def test_invalid(self):
        for row in [call(0, 1), call(3, -1), call(None, 0), call(True, 1)]:
            with self.assertRaises(ValueError):
                totals([row])

    def test_paired_denominator(self):
        both = dict(A=(True, [call(3, 1)]), B=(True, [call(2, 1),call(5, 2)]))
        summary = paired({0:both, 1:both | dict(B=(False,[call(0,0)])),
                          2:both | dict(A=(True,[])), 3:both | dict(A=(False,[call(1,None)]))})
        self.assertEqual(summary["excluded"], 2)
        self.assertEqual(summary["complete"]["pairs"], 2)
        self.assertEqual(summary["both_passed_complete"], dict(pairs=1,
                         B_minus_A=dict(calls=1, output=4, reasoning=2, other_output=2)))
        self.assertIsNone(paired({})["complete"]["B_minus_A"]["output"])
