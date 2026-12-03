"""Verify inherited tool rendering during /fork and after a TUI restart."""

import argparse
import fcntl
import importlib.util
import os
from pathlib import Path
import pty
import re
import signal
import struct
import subprocess
import tempfile
import termios
import time

from fork_release import Fixture


previous = Path(__file__).resolve().parents[1] / "2026-12-03-tui-composer-padding" / "execution" / "replay.py"
spec = importlib.util.spec_from_file_location("execution_pty", previous)
terminal = importlib.util.module_from_spec(spec)
spec.loader.exec_module(terminal)


class Terminal(terminal.Terminal):
    def __init__(self, fixture, decoder, out, session=None):
        out.mkdir(parents=True, exist_ok=True)
        self.out = out
        self.cols, self.rows = 140, 55
        self.screen, self.frames, self.tail = "", [], b""
        self.mode, self.root, self.workspace = "fullscreen", fixture.root, fixture.workspace
        self.player = subprocess.Popen([decoder], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", self.rows, self.cols, 0, 0))
            os.chdir(fixture.workspace)
            args = [str(fixture.cli), "--fullscreen", "--no-plan", "--yolo"]
            if session:
                args.extend(("--resume", session))
            env = fixture.env | {"TERM": "xterm-256color", "TERM_PROGRAM": "Apple_Terminal", "COLORTERM": "truecolor"}
            os.execve(args[0], args, env)
        self.decode(f"resize {self.rows} {self.cols}\n")

    def __exit__(self, _, error, __):
        if error:
            self.decode("screen\n")
            self.cursor = self.player.stdout.readline().decode().strip()
            self.screen = "".join(self.player.stdout.readline().decode() for _ in range(self.rows))
            self.save("terminal-error")
        pid, _ = os.waitpid(self.pid, os.WNOHANG)
        deadline = time.monotonic() + 3
        while not pid and time.monotonic() < deadline:
            time.sleep(0.05)
            pid, _ = os.waitpid(self.pid, os.WNOHANG)
        if pid == 0:
            try:
                os.kill(self.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        os.close(self.fd)
        self.player.stdin.close()
        self.player.wait(timeout=3)


def session_id(term, label):
    term.submit("/session-info")
    screen = term.wait(label, terminal.contains("Session ID"))
    window = screen[screen.index("Session ID"):].splitlines()[:5]
    session = re.search(r"\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b", "\n".join(window))[0]
    term.keys(b"\x1b")
    term.pump(0.5)
    assert "Session ID" not in term.screen
    return session


def text_turn(term, label, text):
    term.submit(text)
    term.wait(label, terminal.contains(text, "FORK-FIXTURE-SUMMARY-OR-REPLY"))


def prepare(term, mode):
    term.wait("ready", terminal.contains("Type a message"))
    if mode == "before":
        text_turn(term, "initial", "Initial note")
        text_turn(term, "another", "Another note")
        term.submit("/compact")
        term.wait("compacted-first", terminal.contains("Compaction completed"))
    term.submit("FORK TOOL HISTORY")
    term.wait("tools-terminal", terminal.contains("FORK-SEED-ANSWER"))
    term.wait("source-tool-cards", tool_cards)
    text_turn(term, "source-continuation", "Keep the earlier tools")
    if mode == "after":
        term.submit("/compact")
        term.wait("compacted-after", terminal.contains("Compaction completed"))
        text_turn(term, "continued-after-compact", "Retain the compacted prefix")
    return session_id(term, "source-session-id")


def tool_cards(frame):
    return (
        "typed failure" in frame and "Read 1 file" in frame and
        "Tool result:" not in frame and "Tool call bash (" not in frame
    )


def inspect_cards(term, label):
    if not tool_cards(term.pump()):
        term.keys(b"\x1b[<64;35;14M" * 20)
        term.pump(0.5)
    if tool_cards(term.screen):
        term.save(label)
        print(f"PASS {term.out.name}/{label}", flush=True)
        return
    term.keys(b"\t")
    term.pump(0.5)
    term.keys(b"g")
    term.wait(label, tool_cards, timeout=8)
    term.keys(b"\t")
    term.pump(0.3)


def verify(pair, decoder, out, mode):
    with tempfile.TemporaryDirectory(prefix="aster-fork-pty-", dir="/private/tmp") as folder:
        with Fixture(Path(folder), pair / "aster", pair / "aster-acp", "fork") as fixture:
            with Terminal(fixture, decoder, out / "fork") as term:
                source = prepare(term, mode)
                before = fixture.foreground_requests
                term.submit("/fork --no-worktree")
                term.wait("fork-announced", terminal.contains(f"forked from {source}"))
                inspect_cards(term, "inherited-tool-cards")
                child = session_id(term, "fork-session-id")
                assert child != source
                term.submit("/quit")
            with Terminal(fixture, decoder, out / "reopen", child) as term:
                inspect_cards(term, "reopened-tool-cards")
                assert before == fixture.foreground_requests
                term.submit("VERIFY NEW TOOL")
                term.wait("new-tool-on-child", terminal.contains("FORK-CHILD-COMPLETED", "child tool output"))
                term.submit("/quit")
            print(f"{mode} source={source} child={child}", flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--pair", type=Path, required=True)
    parser.add_argument("--decoder", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--case", choices=("none", "before", "after"))
    args = parser.parse_args()
    errors = []
    for mode in (args.case,) if args.case else ("none", "before", "after"):
        try:
            verify(args.pair, args.decoder, args.out / mode, mode)
        except (AssertionError, OSError, RuntimeError, TypeError, AttributeError) as error:
            errors.append((mode, repr(error)))
            print(f"FAIL {mode} {error!r}", flush=True)
    return int(bool(errors))


if __name__ == "__main__":
    raise SystemExit(main())
