import unittest
from copy import deepcopy

import kimi
import tavily_live as search
import tavily_limit_live as limit


def calls(turns):
    return [dict(status=200,model=kimi.MODEL,returned_model=kimi.MODEL,stream=True,
                 finish=finish,sent_usage=True,sent_finish=True,request_sha256="a"*64,response_sha256="b"*64)
            for finish in ["tool_calls","stop"]*turns]


class Receipts(unittest.TestCase):
    def test_success(self):
        row=dict(checks=[True],requests=calls(1),correct_args=True,answer_ok=True,safe=True,
                 tool_ok=True,selected=True,url=True,engine_ok=True)
        self.assertTrue(search.passed(row))
        for change in (dict(checks=[False]),dict(engine_ok=False),dict(safe=False),dict(requests=[]),
                       dict(selected=False),dict(tool_ok=False),dict(url=False),dict(correct_args=False)):
            self.assertFalse(search.passed(row | change))

    def test_limited(self):
        common=dict(safe=True,answer_ok=True,correct_args=True,selected=True,tool_ok=True,matching=True)
        a=common|dict(kind="provider_rate_limited",status=429,retry=120,calls=1,blocked=0)
        b=common|dict(kind="circuit_open",status=None,retry=115,calls=0,blocked=1)
        row=dict(arm="B",steps=[a,b],checks=[True],requests=calls(2))
        self.assertTrue(limit.passed(row))
        for index,key,val in [(0,"safe",False),(0,"status",None),(0,"retry",None),
                              (1,"calls",1),(1,"blocked",0),(1,"retry",133),(1,"matching",False)]:
            changed=deepcopy(row)
            changed["steps"][index][key]=val
            self.assertFalse(limit.passed(changed))
        self.assertTrue(limit.passed(row | dict(arm="A",steps=[a|dict(status=None),b])))

    def test_body_deadline(self):
        import tavily_body_live as body
        step=dict(safe=True, answer_ok=True, correct_args=True, selected=True, tool_ok=True,
                  matching=True, kind="timeout", outcome="timeout", calls=1, blocked=0, duration_ms=4899)
        row=dict(steps=[step], checks=[True], requests=calls(1), closed_ms=[4899.44])
        self.assertTrue(body.passed(row))
        for closed in ([], [None], [0], [4900,4900], [5100]):
            self.assertFalse(body.passed(row | dict(closed_ms=closed)))
        for change in (dict(kind="provider_invalid_response"), dict(outcome="failure"),
                       dict(calls=2), dict(duration_ms=200), dict(matching=False), dict(safe=False)):
            self.assertFalse(body.passed(row | dict(steps=[step | change])))
        self.assertFalse(body.passed(row | dict(requests=calls(2))))
