import unittest

from primary_diagnostics import classify, pair_rows
from paired_run import matrix
from paired_tasks import tasks


class PrimaryDiagnostics(unittest.TestCase):
    def test_correct_with_missing_receipt(self):
        row = dict(correct=True, completed=False, passed=False, requests=[
            dict(error="provider_http", status=500), dict(input_tokens=6, cached_tokens=3, output_tokens=5)])
        result = classify(row)
        self.assertEqual(result["outcome"], "correct_incomplete")
        self.assertEqual(result["missing_usage"], 1)
        self.assertEqual(result["errors"], ["provider_http"])

    def test_wrong_answer(self):
        row = dict(correct=False, completed=True, passed=False, requests=[
            dict(input_tokens=6, cached_tokens=3, output_tokens=5)])
        self.assertEqual(classify(row)["outcome"], "wrong_completed")
        self.assertEqual(classify(row)["missing_usage"], 0)

    def test_wrong_order_and_repeat(self):
        selected = tasks()[:1]
        schedule = list(matrix(selected, 1, 10))
        task, repeat, order, _ = schedule[0]
        rows = [dict(task=task["id"], repeat=repeat, arm=arm) for arm in order]
        with self.assertRaisesRegex(ValueError, "allocation"):
            pair_rows(rows[::-1], schedule)
        rows[0]["repeat"] += 1
        with self.assertRaisesRegex(ValueError, "allocation"):
            pair_rows(rows, schedule)

    def test_partial_pair(self):
        with self.assertRaisesRegex(ValueError, "pair count"):
            pair_rows([{}], list(matrix(tasks()[:1], 1, 10)))
