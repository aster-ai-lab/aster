"""Negative controls for the real follow-up PTY driver."""
import unittest

import tui_followup as followup


def turn(*messages):
    return dict(model="gpt", stream=True,
                messages=[dict(role=role, content=text) for role, text in messages])


FIRST = ("user", "first")
REPLY = ("assistant", "".join(followup.replay.CHUNKS))


class FollowupTests(unittest.TestCase):
    def test_wide_response_emission_with_cursor_moves(self):
        first = followup.replay.CHUNKS[0]
        marker = first.encode()
        self.assertTrue(followup.emitted(marker, marker))
        self.assertTrue(followup.emitted("\x1b[7;7H".join(first).encode(), marker))
        self.assertFalse(followup.emitted(first[::-1].encode(), marker))
        self.assertFalse(followup.emitted(marker[:-1], marker))

    def test_same_user_history_different_interruption(self):
        queue = [turn(FIRST), turn(FIRST, REPLY, ("user", "draft"))]
        sent = [turn(FIRST), turn(FIRST, ("user", "draft"))]
        self.assertEqual(followup.history(queue, "queue")["faults"], [])
        self.assertEqual(followup.history(sent, "queue-interject")["faults"], [])
        self.assertEqual(followup.history(queue, "queue-interject")["faults"], ["turn-history"])
        self.assertEqual(followup.history(sent, "queue")["faults"], ["turn-history"])

    def test_queue_editor_command_must_not_reach_the_model(self):
        queued = [turn(FIRST), turn(FIRST, REPLY, ("user", "draft-fix"))]
        self.assertEqual(followup.history(queued, "queue-edit")["faults"], [])
        for text in ("drafte-fix", "draft", "-fix"):
            bad = [turn(FIRST), turn(FIRST, REPLY, ("user", text))]
            self.assertIn("user-history", followup.history(bad, "queue-edit")["faults"])

    def test_interjection_is_delivered_once(self):
        correction = ("user", "correction")
        good = [turn(FIRST), turn(FIRST, correction)]
        self.assertEqual(followup.history(good, "interject")["faults"], [])
        for malformed in (good[:1], good[::-1], good + good[1:],
                          [turn(FIRST), turn(FIRST, correction, correction)]):
            with self.subTest(requests=malformed):
                self.assertIn("user-history", followup.history(malformed, "interject")["faults"])

    def test_matching_faults_or_unrestored_terminal_cannot_pass(self):
        result = dict(streams=2, user_history=[["first"], ["first", "correction"]], history_sha256="abc",
                      second_while_held=True, exit=0, restored=True, faults=[])
        self.assertFalse(followup.differences(dict(A=result, B=result)))
        for key in ("restored", "second_while_held"):
            self.assertIn(key, followup.differences(dict(A=result, B=result | {key: False})))
        fault = result | {"faults": ["delivery"]}
        self.assertEqual(followup.differences(dict(A=fault, B=fault)), ["A-contract", "B-contract"])


if __name__ == "__main__":
    unittest.main()
