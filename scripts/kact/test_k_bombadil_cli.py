"""Corrupt individual fields in a minimal external-driver trace."""
import copy
from unittest import TestCase, mock

import k_bombadil_cli as driver


class TraceTests(TestCase):
    def setUp(self):
        patch = mock.patch.object(driver, "ACTIONS", ["one", "two"])
        patch.start()
        self.addCleanup(patch.stop)
        self.rows = [dict(action=n, result={"exit": 0}) for n in ("two", "one")]
        self.trace = []
        for i in range(3):
            row = self.rows[i-1] if i else None
            action = row["action"] if row else None
            remaining = driver.ACTIONS[:2-i]
            state = dict(pending=remaining, completed=i, total=2, last=action,
                         receipt=driver.cli.digest(row) if row else None)
            meta = dict(action=action, action_taken=action, violations=[], state=state,
                        actions_available=[[n, 1 / len(remaining)] for n in remaining],
                        snapshots=[dict(name="state", value=copy.deepcopy(state))])
            self.trace.append(dict(index=i, metadata=meta))

    def test_complete(self):
        self.assertEqual(driver.check_trace(self.trace, self.rows), ["two", "one"])

    def test_incomplete_or_reordered(self):
        for trace, rows in [(self.trace[:-1], self.rows), (self.trace, self.rows[:-1]),
                            (self.trace, self.rows[::-1]), (self.trace, [self.rows[0]] * 2)]:
            with self.assertRaises(ValueError):
                driver.check_trace(trace, rows)

    def test_modified_observation_or_choice(self):
        for key, value in [("action_taken", "one"), ("action", "one"), ("snapshots", []),
                           ("actions_available", []), ("violations", ["failure"])]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                trace = copy.deepcopy(self.trace)
                trace[1]["metadata"][key] = value
                driver.check_trace(trace, self.rows)

    def test_modified_receipt(self):
        self.rows[-1]["result"]["exit"] = 1
        with self.assertRaises(ValueError):
            driver.check_trace(self.trace, self.rows)
