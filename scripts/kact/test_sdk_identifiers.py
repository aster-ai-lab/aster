import unittest
from collections import Counter
from sdk_identifiers import ARMS, TASKS, compare_output, digest, example, plan


class Identifiers(unittest.TestCase):
    def test_rotation(self):
        cases=list(plan(6))
        for name in TASKS:
            orders=[order for _,task,order in cases if task==name]
            self.assertEqual(len(set(orders)),6)
            for i in range(3):
                self.assertEqual(Counter(order[i] for order in orders), dict.fromkeys(ARMS,2))

    def test_controls(self):
        for name in TASKS:
            prompt, expected=example(name,"a5b2")
            self.assertEqual(expected in prompt,name!="remove")
        self.assertEqual(example("remove","a5b2")[1],"Refa5b2")

    def test_mismatch_distinguishes_delivery_from_transformation(self):
        actual=digest("Ref12")
        row=dict(requests=[dict(stream=True,finish="stop",visible_sha256=actual)]*2,
                 expected_sha256=digest("Ref_12"),without_separator=actual,ok=False,
                 first_raw_sha256=actual,streamed_raw_sha256=actual,second_raw_sha256=actual,
                 exit=0,observations={},model_exact=False,failed=["stream","resume"])
        self.assertEqual(compare_output(row), dict(delivered=True,exact=False,removed=True,resumed_same=True))
        row["second_raw_sha256"]=row["expected_sha256"]
        with self.assertRaises(ValueError):
            compare_output(row)
