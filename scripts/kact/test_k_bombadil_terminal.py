"""Negative controls against the actual PTY artifacts. Set K_BOMBADIL_RESULTS to the matrix folder."""
import json
import os
from pathlib import Path
import shutil
import tempfile
import unittest

import bombadil
import k_bombadil_terminal as tty
from k_bombadil import six


@unittest.skipUnless(os.environ.get("K_BOMBADIL_RESULTS"), "needs native K terminal evidence")
class RecordedTerminal(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.base = Path(os.environ["K_BOMBADIL_RESULTS"]).resolve()/"terminal"
        cls.engine = bombadil.install()

    def copy(self, name):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        case = Path(tmp.name)/name
        shutil.copytree(self.base/(name+"-1"), case)
        self.name, self.folder = name, case
        self.file = case/"run.json"
        self.row = json.loads(self.file.read_bytes())
        self.audit()

    def audit(self):
        return tty.audit(self.engine, tty.scenarios()[self.name], self.name, self.folder)

    def rejected(self, pattern):
        tty.save(self.file, self.row)
        with self.assertRaisesRegex(ValueError, pattern):
            self.audit()

    def test_trace_truncated_even_after_digest_update(self):
        self.copy("editor")
        trace = self.folder/"trace.bin"
        trace.write_bytes(trace.read_bytes()[:-1])
        self.row["trace"] = tty.sha(trace)
        self.rejected("trace|state|terminal|steps")

    def test_scenario_substitution(self):
        self.copy("editor")
        spec = self.folder/"terminal.ts"
        spec.write_text(spec.read_text().replace("UnicodeOK", "Changed"))
        self.row["spec"] = tty.sha(spec)
        self.rejected("specification changed")

    def test_wrong_model_input(self):
        self.copy("resize")
        self.row["requests"][0]["users"] = ["unrelated"]
        self.rejected("turn sequence")

    def test_invalid_clock(self):
        self.copy("read-history")
        self.row["requests"][0]["elapsed"] = -99
        self.rejected("request time")

    def test_wrong_role(self):
        self.copy("read-history")
        self.row["requests"][0]["role"] = "tool"
        self.rejected("request role")

    def test_ui_without_agent(self):
        self.copy("read-history")
        self.row["agent"] = False
        self.rejected("missing ACP")

    def test_missing_tool_history(self):
        self.copy("read-history")
        self.row["requests"][1]["role"] = "user"
        self.rejected("missing tool")

    def test_unapproved_file(self):
        self.copy("permission-reject")
        self.row["write"] = "verified"
        self.row["files"].append("report.txt")
        self.rejected("incorrect file")

    def test_missing_write(self):
        self.copy("permission-allow")
        self.row["write"] = None
        self.rejected("incorrect file")

    def test_missing_second_write(self):
        self.copy("permission-session")
        self.row["second"] = None
        self.rejected("incorrect second write")

    def test_early_queue(self):
        self.copy("queue-batch")
        self.row["release"] = self.row["requests"][-1]["elapsed"]+2
        self.rejected("wrong order")

    def test_late_intervention(self):
        self.copy("interject")
        self.row["release"] = self.row["requests"][0]["elapsed"]
        self.rejected("late intervention")

    def test_unintended_extra_turn(self):
        self.copy("history-revert")
        self.row["requests"].append(self.row["requests"][-1])
        self.rejected("turn sequence")


class ReplayTests(unittest.TestCase):
    def test_copied_replay(self):
        with tempfile.TemporaryDirectory() as tmp:
            rows = [dict(trace=str(n), count=2) for n in range(3)]
            with self.assertRaisesRegex(ValueError, "copied replay"):
                six(rows, rows, 2, Path(tmp))


if __name__ == "__main__":
    unittest.main()
