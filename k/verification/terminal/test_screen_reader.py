"""A PTY may split one synchronized panel across several reads."""
import os
from pathlib import Path
import tempfile
import unittest

if os.name == "posix":
    from chat_checks import screen_reader, synchronized_frames


@unittest.skipUnless(os.name == "posix", "requires a POSIX terminal observer")
class PanelReads(unittest.TestCase):
    def check_fragment(self, ktui):
        with tempfile.TemporaryDirectory() as tmp:
            observe = screen_reader(Path(tmp), ktui)
            prefix = b"\x1b[?1049h\x1b[?2026h\x1b[1;1HReady\x1b[?2026l"
            panel = b"\x1b[?2026h\x1b[1;1HDoctor\x1b[2;1HFindings\x1b[27;97HMode\x1b[?2026l"
            self.assertIn(b"Ready", observe(prefix))
            for end in (panel.index(b"Doctor") + 6, len(panel) - 1):
                self.assertNotIn(b"Doctor", observe(prefix + panel[:end]))
            complete = observe(prefix + panel)
            self.assertIn(b"Doctor", complete)
            self.assertIn(b"Findings", complete)
            self.assertIn(b"Mode", complete)
            next_paint = b"\x1b[?2026h\x1b[1;1HClosed\x1b[?2026l"
            data = panel + next_paint
            for split in (0, len(panel) - 1, len(panel), len(data)):
                frames = list(synchronized_frames(observe, prefix, data[:split]))
                offset = frames[-1][0] if frames else 0
                frames.extend(synchronized_frames(observe, prefix, data, offset))
                self.assertEqual([pos for pos, _ in frames], [len(panel), len(data)])
                self.assertIn(b"Doctor", frames[0][1])
                self.assertNotIn(b"Closed", frames[0][1])
                self.assertIn(b"Closed", frames[1][1])
                self.assertNotIn(b"Doctor", frames[1][1])

    def test_ktui(self):
        self.check_fragment(True)

    @unittest.skipUnless(os.environ.get("TUI_ANCHOR"), "requires TUI_ANCHOR Cargo artifact")
    def test_vt_replay(self):
        self.check_fragment(False)
