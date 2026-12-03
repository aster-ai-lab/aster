"""Capture the paired CLI in macOS Terminal with its real Fira Code profile."""
import argparse
import importlib.util
import os
from pathlib import Path
import shlex
import signal
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
import replay_pager as replay

EVIDENCE = Path(__file__).resolve().parent
TERMINAL = EVIDENCE.parent / "2026-12-02-tui-recovery-acceptance" / "terminal_replay.py"
spec = importlib.util.spec_from_file_location("terminal", TERMINAL)
native = importlib.util.module_from_spec(spec)
spec.loader.exec_module(native)


def visual(pair, output):
    with tempfile.TemporaryDirectory(prefix="metadata-fira-") as scratch:
        root = Path(scratch)
        with replay.Fixture(root, pair) as fixture:
            launcher, pid = root / "launch", root / "pid"
            env = {**fixture.env, "TERM": "xterm-256color", "TERM_PROGRAM": "Apple_Terminal"}
            command = shlex.join([
                "/usr/bin/env", "-i", *(f"{key}={value}" for key, value in env.items()),
                str(fixture.cli), "--fullscreen", "--model", f"mock/{replay.chrome.MODEL}",
            ])
            start = f"echo $$ > {shlex.quote(str(pid))}\nexec {command}"
            launcher.write_text(
                f"cd {shlex.quote(str(fixture.workspace))}\n"
                f"/bin/sh -c {shlex.quote(start)}\n"
                'echo "Aster exit $?"\n/bin/sleep 50\n',
                encoding="utf-8",
            )
            win, tty = native.osa(native.START_WINDOW, launcher).split("|")

            def terminal(action, value=""):
                script = """on run argv
tell application "Terminal"
  set w to window id (item 1 of argv as integer)
  set t to tab 1 of w
  if tty of t is not item 2 of argv then error "unexpected TTY"
  ACTION
end tell
end run""".replace("ACTION", action)
                return native.osa(script, win, tty, value)

            def send(text):
                terminal('do script (item 3 of argv) in t\n  return "sent"', text)

            def wait(label, check, seconds=15):
                deadline = time.monotonic() + seconds
                while time.monotonic() < deadline:
                    screen = terminal("return contents of tab 1 of w as text")
                    if check(screen):
                        return screen
                    if "Aster exit " in screen:
                        break
                    time.sleep(.2)
                (output / f"{label}-unobserved.txt").write_text(screen + "\n", encoding="utf-8")
                raise AssertionError(f"{label} was not observed")

            def capture(label, cols, rows, labels):
                terminal("set number of columns of t to (item 3 of argv as integer)", cols)
                terminal("set number of rows of t to (item 3 of argv as integer)", rows)
                want = f"FiraCode-Regular|{cols}|{rows}"
                actual = terminal('return (font name of t) & "|" & (number of columns of t as text) & "|" & (number of rows of t as text)')
                assert actual == want, actual
                size = subprocess.check_output(["stty", "-f", tty, "size"], text=True).strip()
                assert size.split() == [str(rows), str(cols)], size
                screen = wait(label, lambda frame: all(label in frame for label in labels))
                (output / f"{label}.txt").write_text(want + "\n" + screen + "\n", encoding="utf-8")
                subprocess.run(["screencapture", "-x", "-o", "-l" + win, str(output / f"{label}.png")],
                               check=True, timeout=20)
                print(label, want, "stty", size, flush=True)

            try:
                font = native.REPO / "scripts/terminal-fira-code.applescript"
                assert subprocess.check_output(["osascript", str(font), tty], text=True, timeout=15).strip() == "FiraCode-Regular"
                startup = wait("startup", lambda frame: "Type a message" in frame or "Do you trust the contents" in frame)
                if "Do you trust the contents" in startup:
                    send("y")
                    wait("composer", lambda frame: "Type a message" in frame)
                send("Check retry settlement and verification.")
                capture("running-title", 96, 28, (replay.TITLE, "Queue a follow-up"))
                assert fixture.holding.is_set(), fixture.calls
                fixture.finished.set()
                labels = (replay.TITLE, replay.SUGGESTION, "accept suggestion")
                capture("settled-wide", 96, 28, labels)
                capture("settled-narrow", 68, 18, labels)
                assert sorted(fixture.calls) == ["ordinary", "suggestion", "title"], fixture.calls
                assert not fixture.handlers, fixture.handlers
            finally:
                fixture.finished.set()
                if pid.is_file():
                    try:
                        os.kill(int(pid.read_text(encoding="utf-8").strip()), signal.SIGTERM)
                    except ProcessLookupError:
                        pass
                time.sleep(1)
                try:
                    terminal("close w")
                except (RuntimeError, subprocess.SubprocessError):
                    pass


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("pair", type=lambda path: Path(path).resolve())
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    visual(args.pair, args.output)
