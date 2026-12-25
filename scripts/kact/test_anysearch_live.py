import unittest

import anysearch_live
import anysearch_limit_live
import mixed_provider_live
from test_tavily_live import calls


class SearchReceipts(unittest.TestCase):
    def test_mixed_requires_both_endpoints(self):
        r = dict(tavily=[True], anysearch=[True], requests=calls(1), tools=[True],
                 correct_args=True, answer_ok=True, selected=True, api_ok=True, url=True, safe=True)
        self.assertTrue(mixed_provider_live.passed(r))
        for change in (dict(tavily=[]), dict(anysearch=[False]), dict(safe=False),
                       dict(api_ok=False), dict(requests=[]), dict(anysearch=[True, True])):
            self.assertFalse(mixed_provider_live.passed(r | change))

    def test_anysearch_requires_matching_receipt(self):
        r = dict(checks=[True], requests=calls(1), correct_args=True, answer_ok=True,
                 safe=True, tool_ok=True, selected=True, url=True, engine_ok=True)
        self.assertTrue(anysearch_live.passed(r))
        for change in (dict(checks=[]), dict(engine_ok=False), dict(answer_ok=False),
                       dict(url=False), dict(requests=calls(2))):
            self.assertFalse(anysearch_live.passed(r | change))

    def test_circuit_does_not_contact_endpoint_again(self):
        common = dict(safe=True, answer_ok=True, correct_args=True, selected=True, tool_ok=True, matching=True)
        first = common | dict(kind="provider_rate_limited", status=429, retry=120, calls=1, blocked=0)
        next_turn = common | dict(kind="circuit_open", status=None, retry=114, calls=0, blocked=1)
        r = dict(arm="B", steps=[first, next_turn], checks=[True], requests=calls(2))
        self.assertTrue(anysearch_limit_live.passed(r))
        self.assertFalse(anysearch_limit_live.passed(r | dict(steps=[first, next_turn | dict(calls=1)])))
        self.assertFalse(anysearch_limit_live.passed(r | dict(checks=[True, True])))

    def test_application_error_is_not_http_failure(self):
        import anysearch_errors_live as errors
        common = dict(safe=True, answer_ok=True, correct_args=True, selected=True, tool_ok=True,
                      matching=True, status=None)
        first = common | dict(kind="provider_rate_limited", retry=120, calls=1, blocked=0)
        second = common | dict(kind="circuit_open", retry=105, calls=0, blocked=1)
        row = dict(case="rpc", steps=[first,second], requests=calls(2), checks=[True])
        self.assertTrue(errors.passed(row))
        for bad in (dict(status=429), dict(retry=None), dict(kind="provider_invalid_response")):
            self.assertFalse(errors.passed(row | dict(steps=[first|bad,second])))
        for case, kind in (("tool","provider_authentication"),("nested","provider_quota")):
            other = row | dict(case=case, steps=[first | dict(kind=kind, retry=None),second])
            self.assertTrue(errors.passed(other))
            self.assertFalse(errors.passed(other | dict(case="rpc")))

    def test_recovery_requires_pause_and_subsequent_search(self):
        import anysearch_recovery_live as recovery
        common = dict(safe=True, answer_ok=True, correct_args=True, selected=True, tool_ok=True,
                      matching=True, status=None)
        first = common | dict(kind="provider_rate_limited", retry=recovery.WAIT, calls=1, blocked=0)
        second = common | dict(kind="circuit_open", retry=15, calls=0, blocked=1)
        ok = common | dict(success=True, calls=1, blocked=0)
        events = [dict(valid=True, elapsed_ms=t) for t in (0, 23000, 25000)]
        row = dict(steps=[first, second, ok, ok], events=events, requests=calls(4))
        self.assertTrue(recovery.passed(row))
        for change in (dict(events=events[:2]), dict(events=[events[0],dict(valid=True,elapsed_ms=15000),events[2]]),
                       dict(steps=[first,second,ok,ok|dict(success=False)]),
                       dict(steps=[first,second|dict(calls=1),ok,ok]), dict(requests=calls(3))):
            self.assertFalse(recovery.passed(row | change))
