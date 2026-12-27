"""Set TUI_ANCHOR to the Cargo tui_913_real_llm test executable for VT replay."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import tui_frames as frames


def checkpoint(data, name="paint", rows=4, cols=20):
    return dict(event=name, rows=rows, columns=cols, bytes_hex=data.hex())


class RecordingTests(unittest.TestCase):
    def test_incomplete_recording(self):
        event = checkpoint(b"x")
        for bad in ([], [checkpoint(b"")], [event | {"rows": True}], [event | {"columns": 0}],
                    [event | {"bytes_hex": "ff 00"}], [event | {"bytes_hex": "a"}],
                    [event | {"event": " "}], [event | {"mask": "header"}]):
            with self.subTest(recording=bad), self.assertRaises(ValueError):
                frames.encode(bad)

    def test_event_alignment_is_required_before_rendering(self):
        a, b = checkpoint(b"x"), checkpoint(b"y", "submit")
        for bad in ([a], [b, a], [a, b | {"rows": 5}]):
            with self.subTest(recording=bad), self.assertRaises(ValueError):
                frames.compare(None, [a, b], bad)

    def test_open_paint_cannot_cross_an_input_boundary(self):
        for data in (b"\x1b[?2026hX", b"\x1b[?2026h\x1b[?2026hX\x1b[?2026l"):
            with self.subTest(data=data), self.assertRaises(ValueError):
                frames.synchronized(None, [checkpoint(data)])


@unittest.skipUnless(os.getenv("TUI_ANCHOR"), "requires TUI_ANCHOR Cargo artifact")
class ObserverTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temporary = tempfile.TemporaryDirectory()
        cls.addClassCleanup(temporary.cleanup)
        cls.observer = Path(temporary.name) / ("frames" + frames.EXE)
        frames.build_observer(Path(os.environ["TUI_ANCHOR"]), cls.observer)

    def test_equivalent_output_sequences_and_resize(self):
        first = checkpoint(b"abc\r")
        resize = checkpoint(b"\n\xe4\xb8\xad", "resize", 8, 30)
        a = [first, resize]
        b = [checkpoint(b"abc\x1b[1G"), resize]
        self.assertTrue(frames.compare(self.observer, a, b)["equal"])
        _, data = frames.encode(a)
        raw = subprocess.check_output([self.observer], input=data)
        screen = json.loads(raw.splitlines()[1])
        self.assertEqual(screen["size"], [8, 30])
        self.assertEqual(screen["rows"][0]["cells"][0]["text"], "a")
        self.assertTrue(screen["rows"][1]["cells"][0]["wide"])
        self.assertTrue(screen["rows"][1]["cells"][1]["continuation"])

    def test_synchronized_replay_detects_transient_and_extra_paints(self):
        def paint(data):
            return b"\x1b[?2026h" + data + b"\x1b[?2026l"

        def replay(first):
            return frames.synchronized(self.observer, [
                checkpoint(first + paint(b"\rZ") + b"\x1b[3G"),
                checkpoint(paint(b"!"), "typed"),
            ])

        base = replay(paint(b"X\r"))
        self.assertEqual(base, replay(paint(b"X\x1b[1G")))
        other = replay(paint(b"Y\r"))
        self.assertNotEqual(base[0][0], other[0][0])
        self.assertEqual(base[0][1], other[0][1])
        self.assertNotEqual(base, replay(paint(b"X\r") + paint(b"")))
        self.assertEqual([len(group) for group in base], [2, 1])
        expected = frames.compare(self.observer, [checkpoint(b"Z\x1b[3G!")], [checkpoint(b"Z\x1b[3G!")])
        self.assertEqual(base[1][0], expected["frames"][0]["baseline_sha256"])

    def test_transient_last_cell_difference_and_redaction(self):
        paint = b"\x1b[4;20H"
        end = checkpoint(b"\x1b[2J\x1b[H", "clear")
        result = frames.compare(self.observer, [checkpoint(paint + b"x"), end],
                                [checkpoint(paint + b"y"), end])
        self.assertFalse(result["equal"])
        self.assertEqual(result["frames"][0]["difference"], ["rows", 3, "cells", 19, "text"])
        self.assertTrue(result["frames"][1]["equal"])
        self.assertNotIn('"x"', json.dumps(result))

    def test_cell_attributes_survive_reset(self):
        for sgr, field in (("1", "bold"), ("3", "italic"), ("4", "underline"), ("7", "inverse"),
                           ("38;2;1;2;3", "fg"), ("48;5;120", "bg")):
            with self.subTest(sgr=sgr):
                color = checkpoint(f"\033[{sgr}mX\033[0m".encode())
                result = frames.compare(self.observer, [checkpoint(b"X")], [color])
                self.assertEqual(result["frames"][0]["difference"], ["rows", 0, "cells", 0, field])

    def test_terminal_modes_without_text_change(self):
        for command, field in ((b"[?1049h", "alternate"), (b"[?25l", "hidden"), (b"[2C", "cursor"),
                               (b"[?2004h", "bracketed_paste"), (b"[?1000h", "mouse"),
                               (b"[?1006h", "mouse_encoding"), (b"[?1h", "application_cursor"),
                               (b"=", "application_keypad"), (b"]2;fixture\7", "title")):
            with self.subTest(command=command):
                result = frames.compare(self.observer, [checkpoint(b"\r")], [checkpoint(b"\033" + command)])
                self.assertEqual(result["frames"][0]["difference"][0], field)

    def test_scrollback_longer_than_viewport(self):
        tail = b"\r\n" * 12
        a = checkpoint(b"a" + tail)
        b = checkpoint(b"b" + tail)
        result = frames.compare(self.observer, [a], [b])
        self.assertEqual(result["frames"][0]["difference"], ["scrollback_sha256", 0])

    def test_history_overflow_and_truncated_frames_are_errors(self):
        _, data = frames.encode([checkpoint(b"\n" * 4100, rows=2, cols=2)])
        for bad in (data, data[:-1], data[:3]):
            result = subprocess.run([self.observer], input=bad, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(result.stdout)


if __name__ == "__main__":
    unittest.main()
