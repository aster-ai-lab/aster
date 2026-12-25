from unittest import TestCase
from search_circuit import validate


class CircuitEvidence(TestCase):
    def test_only_fourth_is_suppressed_and_new_session_connects(self):
        rows = [dict(step=i, session=int(i==4), calls=1, correct_args=True, answer_ok=True,
                     kind="circuit_open" if i==3 else "failure", connections=int(i!=3),
                     blocked=int(i==3), retry=35 if i==3 else None) for i in range(5)]
        validate(rows)
        for i,key,bad in [(0,"calls",2),(1,"correct_args",False),(2,"connections",0),
                          (3,"retry",0),(3,"connections",1),(4,"session",0),(4,"blocked",1)]:
            changed = [dict(r) for r in rows]
            changed[i][key] = bad
            with self.assertRaises(ValueError):
                validate(changed)
        with self.assertRaises(ValueError):
            validate(rows[:-1])

    def test_late_notifications_only_from_prior_session(self):
        from search_circuit import late_notice
        packet = dict(method="session/update", params=dict(sessionId="previous",update={"sessionUpdate":"usage_update"}))
        self.assertTrue(late_notice(packet, "previous"))
        self.assertFalse(late_notice(packet, "other"))
        self.assertFalse(late_notice(packet | {"id":1}, "previous"))
        packet["params"]["update"]["sessionUpdate"] = "tool_call"
        self.assertFalse(late_notice(packet,"previous"))

    def test_interleaved_notifications_use_separate_session_handlers(self):
        from collections import Counter
        from types import SimpleNamespace
        from unittest.mock import Mock
        import kimi
        from live_features import FeatureWire
        from search_circuit import step

        # Stop before sending a request. Inject interleaved ACP notifications
        # into the exact dispatcher installed for the fifth probe.
        wire = FeatureWire.__new__(FeatureWire)
        wire.session, wire.case, wire.work = "previous", "web_http_proxy", "."
        wire.row, wire.events, wire.responses, wire.correlated = {}, Counter(), {}, set()
        wire.usage_events, wire.text, wire.notices, wire.call_details = [], [], [], {}
        wire.prompt_start = None
        wire.call = Mock(return_value=({"sessionId":"next","models":{"currentModelId":kimi.SELECTED}},0))
        wire.prompt = Mock(side_effect=StopIteration)
        server = SimpleNamespace(server_address=("127.0.0.1", 0), connections=0, late=0, unexpected_prior=0, notices=[])
        with self.assertRaises(StopIteration):
            step(wire, server, 4)
        def emit(session):
            wire.process(dict(method="session/update",params=dict(sessionId=session,update=dict(
                sessionUpdate="agent_message_chunk",content=dict(type="text",text=session)))), 0)
        emit("previous")
        emit("next")
        emit("previous")
        self.assertEqual(wire.text, ["next"])
        self.assertEqual(wire.events["agent_message_chunk"], 1)
        self.assertEqual(server.late, 2)
        with self.assertRaisesRegex(ValueError, "foreign_session"):
            emit("other")
        with self.assertRaisesRegex(ValueError, "foreign_session"):
            wire.process(dict(id=9,method="session/request_permission",params=dict(sessionId="previous")),0)
        self.assertEqual(server.unexpected_prior, 1)
