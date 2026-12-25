import unittest

from search_health_live import observed


class HealthOverride(unittest.TestCase):
    def setUp(self):
        self.steps = []
        for i in range(5):
            blocked = 0 < i < 4
            self.steps.append(dict(step=i, session=int(i==4), calls=1, correct_args=True, answer_ok=True,
                                   kind="circuit_open" if blocked else "failure", blocked=int(blocked),
                                   connections=int(not blocked), retry=120-i if blocked else None))

    def test_first_failure_suppresses_three_attempts_then_new_session_connects(self):
        self.assertTrue(observed(self.steps))
        self.assertFalse(observed(self.steps[:-1]))

    def test_reject_default_delay_leaked_calls_and_missing_session_isolation(self):
        for i, update in [(1,dict(retry=65)), (1,dict(retry=133)), (2,dict(retry=125)),
                          (1,dict(kind="failure",blocked=0,connections=1)), (3,dict(connections=1)),
                          (4,dict(session=0)), (4,dict(connections=0)), (0,dict(correct_args=False)),
                          (0,dict(answer_ok=False)), (3,dict(calls=2))]:
            rows = self.steps.copy()
            rows[i] = dict(rows[i], **update)
            with self.subTest(i=i, update=update):
                self.assertFalse(observed(rows))
