"""Drive a real paired K scheduler through the terminal, with a loopback provider."""
from contextlib import ExitStack
import json
import os
from pathlib import Path
import tempfile
import threading
import time
import unittest

if os.name == "posix":
    from k_bombadil_slash import Terminal, LEAVE
    from k_tui_screen import Screen


class Requests(list):
    def __init__(self, model):
        super().__init__()
        self.model = model
        self.fires = []
        self.changed = threading.Condition()

    def append(self, request):
        with self.changed:
            super().append(request)
            if request.get("stream"):
                if "FIRE_PROBE" in json.dumps(request["messages"][-1]):
                    self.fires.append((time.monotonic(), request))
                    self.model.extra_chunks = [f"DETACHED_RESULT_{len(self.fires)}"]
                else:
                    self.model.extra_chunks = ["MAIN_RESULT"]
            self.changed.notify_all()

    def fired(self, count, timeout):
        with self.changed:
            return self.changed.wait_for(lambda: len(self.fires) >= count, timeout)


@unittest.skipUnless(os.name == "posix" and os.environ.get("ASTER_K_PAIR"), "requires a paired K terminal")
class Loops(unittest.TestCase):
    def setUp(self):
        stack = self.enterContext(ExitStack())
        home = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve() / "home"
        self.term = Terminal(stack, Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True), home)
        self.calls = self.term.model.requests = Requests(self.term.model)
        self.opened(self.term.start())

    def opened(self, output):
        self.screen = Screen(self.term.master, 40, 135)
        self.screen.pending = output
        self.screen.observe("", "mock/gpt", "Type a message")

    def submit(self, text, *markers):
        self.screen.observe(text, text)
        return self.screen.observe("\r", *markers, "Add a follow-up")

    def test_rejected_request_and_interval_question_never_reach_provider(self):
        self.submit("/loop", "No scheduled loops.")
        self.submit("/loop cancel loop-7", "No such loop in this session.")
        self.submit("/loop 0m Invalid", "Use /loop 5m")
        self.screen.observe("/loop verify the build\r", "How often?", "/loop verify the build every")
        self.screen.observe("5m", "/loop verify the build every 5m")
        self.assertFalse(self.calls)

    def test_management_and_exit_clear_the_session(self):
        self.submit("/loop 30m FIRE_PROBE", "Scheduled loop-1 every 1800s.", "DETACHED_RESULT_1")
        self.submit("/tasks", "Scheduled loops", "loop-1  every 1800s")
        self.submit("/tasks stop loop-1", "Task stopped.")
        self.submit("/loop list", "No scheduled loops.")
        self.submit("/loop every 2 days FIRE_PROBE", "Scheduled loop-2 every 172800s.", "DETACHED_RESULT_2")
        self.term.turn(b"/exit\r", LEAVE)
        self.term.close()
        self.opened(self.term.start())
        self.submit("/loop", "No scheduled loops.")
        self.assertEqual(len(self.calls.fires), 2)

    def test_real_minimum_interval_detached_context_and_cancellation(self):
        self.submit("PRIVATE_PARENT", "MAIN_RESULT")
        started = time.monotonic()
        self.submit("/loop FIRE_PROBE every 1s", "Scheduled loop-1 every 60s.", "DETACHED_RESULT_1")
        self.assertLess(self.calls.fires[0][0] - started, 15)
        self.submit("/loop status", "loop-1  every 60s", "waiting")
        self.assertTrue(self.calls.fired(2, 75), "no second firing")
        self.screen.observe("", "DETACHED_RESULT_2", "loop-1 completed")
        self.submit("/loop cancel loop-1", "Cancelled loop-1.")
        self.submit("/loop list", "No scheduled loops.")
        first, second = self.calls.fires
        self.assertGreaterEqual(second[0] - started, 59.9)
        self.assertGreater(second[0], first[0])
        for _, request in self.calls.fires:
            self.assertNotIn("PRIVATE_PARENT", json.dumps(request))
            self.assertNotIn("DETACHED_RESULT", json.dumps(request))
            self.assertEqual(request["messages"][-1]["role"], "user")
            self.assertFalse({"task", "write", "edit", "patch", "bash"}.intersection(
                t["function"]["name"] for t in request.get("tools", [])))
        self.assertFalse(self.calls.fired(3, 62), "cancelled job ran again")
        self.assertEqual(len([r for r in self.calls if r.get("stream")]), 3)


if __name__ == "__main__":
    unittest.main()
