"""Negative controls for a recorded multi-turn live run. Never sends provider requests."""
import json
import os
from pathlib import Path
import unittest

import k_bombadil_long as long


@unittest.skipUnless(os.environ.get("K_BOMBADIL_LONG"), "requires saved Kimi run")
class LongSession(unittest.TestCase):
    def setUp(self):
        base = Path(os.environ["K_BOMBADIL_LONG"]).resolve()
        self.record = json.loads((base/"run.json").read_bytes())
        self.assertEqual(self.record["model"], long.kimi.SELECTED)
        self.turns = long.task(self.record["values"])
        self.phases = self.record["phases"]
        self.main = [r for r in self.record["rows"] if r["stream"]]
        long.check_session(self.record, self.turns)
        long.check_requests(self.record, self.turns, True)

    def test_resume_created_another_session(self):
        self.phases[1]["session"] = "other"
        with self.assertRaisesRegex(ValueError, "session changed"):
            long.check_session(self.record, self.turns)

    def test_duplicate_phase_trace(self):
        self.phases[2]["trace"] = self.phases[0]["trace"]
        with self.assertRaisesRegex(ValueError, "reused phase"):
            long.check_session(self.record, self.turns)

    def test_history_dropped_on_reopen(self):
        del self.phases[1]["events"][0]
        with self.assertRaisesRegex(ValueError, "wrong persisted history"):
            long.check_session(self.record, self.turns)

    def test_missing_final_completion(self):
        self.phases[-1]["events"].pop()
        with self.assertRaisesRegex(ValueError, "wrong persisted history"):
            long.check_session(self.record, self.turns)

    def test_missing_first_prompt_at_restart(self):
        self.main[5]["has_prompt"] = False
        with self.assertRaisesRegex(ValueError, "missing initial"):
            long.check_requests(self.record, self.turns, True)

    def test_hidden_value_known_before_read(self):
        self.main[10]["witness_visible"] = True
        with self.assertRaisesRegex(ValueError, "independent read"):
            long.check_requests(self.record, self.turns, True)

    def test_old_region_in_final_manifest(self):
        old = self.turns[-1][1].replace(self.record["values"][-1], self.record["values"][3])
        self.main[-1]["visible_sha256"] = long.kimi.digest(old.encode())
        with self.assertRaisesRegex(ValueError, "upstream reply mismatch on turn 12"):
            long.check_requests(self.record, self.turns, True)

    def test_budget_exceeded(self):
        self.record["rows"] *= 51
        with self.assertRaisesRegex(ValueError, "budget"):
            long.check_requests(self.record, self.turns, True)


if __name__ == "__main__":
    unittest.main()
