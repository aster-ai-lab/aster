"""Check real K workflow launches, continuations and stored scripts in a private PTY."""
from contextlib import ExitStack
import json
import os
from pathlib import Path
import tempfile
import threading
import unittest

if os.name == "posix":
    from k_bombadil_slash import Terminal
    from k_tui_screen import Screen
    from replay import Model


class Provider(Model if os.name == "posix" else object):
    def do_POST(self):
        if not self.server.release.is_set():
            self.server.entered.set()
            if not self.server.release.wait(30):
                return self.send_error(504)
        self.server.extra_chunks = [f"ISOLATED_OUTPUT_{len(self.server.requests) + 1}"]
        return super().do_POST()


@unittest.skipUnless(os.name == "posix" and os.environ.get("ASTER_K_PAIR"), "requires a paired K terminal")
class Workflows(unittest.TestCase):
    def setUp(self):
        stack = self.enterContext(ExitStack())
        self.home = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve() / "home"
        self.term = Terminal(stack, Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True), self.home)
        self.server = self.term.model
        self.server.RequestHandlerClass = Provider
        self.server.entered = threading.Event()
        self.server.release = threading.Event()
        self.server.release.set()
        stack.callback(self.server.release.set)
        self.screen = Screen(self.term.master, 40, 135)
        self.screen.pending = self.term.start()
        self.screen.observe("", "mock/gpt", "Type a message")

    def submit(self, text, *markers):
        self.screen.observe(text, text)
        return self.screen.observe("\r", *markers, "Add a follow-up")

    def script(self, body, name="review", filename="work.rhai", root=None):
        folder = (root or self.term.work) / ".aster/workflows"
        folder.mkdir(parents=True, exist_ok=True)
        file = folder / filename
        source = 'let meta = #{ name: "' + name + '", description: "Review example" };\n' + body
        file.write_text(source)
        return file

    def test_pause_and_save_use_frozen_script_and_real_child_results(self):
        file = self.script('phase("Plan"); let a = agent("Inspect " + args.target); '
                           'pause("approval", "Check before continuing"); phase("Report"); '
                           'agent("Explain " + a.output + " for " + args.target);')
        original = file.read_text()
        self.script('agent("LOWER_PRIORITY");', root=self.home, filename="other.rhai")
        self.submit('/workflow review --agent-budget 2 {"target":"ORIGINAL"}',
                    "Workflow review", "review paused", "Check before continuing")
        self.assertEqual(len(self.server.requests), 1)
        self.assertEqual(self.server.requests[0]["messages"][-1]["content"], "Inspect ORIGINAL")
        file.write_text(original.replace("Explain ", "REPLACED "))
        self.submit("/workflow save review", "Saved user workflow review.")
        saved = self.home / ".aster/workflows/review.rhai"
        self.assertEqual(saved.read_text(), original)
        saved.write_text("CONCURRENT_EDIT")
        self.submit("/workflow save review", "Existing files were left unchanged.")
        self.assertEqual(saved.read_text(), "CONCURRENT_EDIT")
        self.submit("/workflow resume review", "Resumed review.", "review completed", "ISOLATED_OUTPUT_2")
        self.assertEqual(len(self.server.requests), 2)
        second = self.server.requests[-1]["messages"]
        self.assertIn("Explain ", second[-1]["content"])
        self.assertIn("ISOLATED_OUTPUT_1", second[-1]["content"])
        self.assertIn("for ORIGINAL", second[-1]["content"])
        self.assertNotIn("REPLACED", json.dumps(second))
        self.assertEqual(len([m for m in second if m["role"] == "user"]), 1)
        self.submit("/workflow", "review  completed", "Report", "2/2 agents")
        self.assertEqual(len(self.server.requests), 2)

    def test_handle_numbering_budget_cap_and_explicit_stop(self):
        self.script('agent("step one"); agent("step two");')
        self.submit("/workflow review --agent-budget 1", "review agent budget reached", "Agent budget reached.")
        self.submit("/workflow resume review", "Bare resume cannot increase the agent budget.")
        self.submit("/workflow stop", "Choose a run by name.")
        self.submit("/workflow stop review", "Stopped review.")
        self.script('pause("First pause"); agent("never sent");')
        self.submit("/workflow review", "review-2 paused", "First pause")
        self.submit("/workflow save review-2", "Choose a new meta.name")
        self.submit("/workflow stop review-2", "Stopped review-2.")
        self.submit("/workflow resume review-2", "Cannot resume a run that is stopped.")
        self.assertEqual(len(self.server.requests), 1)

    def test_user_pause_finishes_only_the_active_step(self):
        self.server.release.clear()
        self.script('phase("Check"); agent("FIRST"); agent("SECOND");')
        self.submit("/workflow review", "Workflow review  running")
        self.assertTrue(self.server.entered.wait(10))
        self.submit("/workflow pause review", "Paused review.")
        self.server.release.set()
        self.submit("/tasks", "review step 1")
        self.submit("/workflow", "review  paused", "1/2 agents", "ISOLATED_OUTPUT_1")
        self.assertEqual(len(self.server.requests), 1)
        self.submit("/workflow resume review", "review completed", "ISOLATED_OUTPUT_2")
        self.assertEqual(len(self.server.requests), 2)

    def test_no_partial_execution_or_model_fallback(self):
        self.script('agent("NEVER"); unknown("side effect");')
        self.submit("/workflow review", "No steps were started.")
        self.submit('/workflow review {"target":', "Expected workflow flags")
        self.submit("/workflow review --effort unknown", "Expected workflow flags")
        self.submit("/workflow review --agent-budget 0", "Expected workflow flags")
        self.submit("/workflow nothing", "No enabled workflow")
        self.submit("/workflow stop other", "No such workflow run")
        self.submit("/workflow", "No workflow runs")
        self.assertFalse(self.server.requests)


if __name__ == "__main__":
    unittest.main()
