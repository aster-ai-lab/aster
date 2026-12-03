"""Run the existing macOS Terminal fixture and restore the original foreground app."""

import argparse
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time

EVIDENCE = Path(__file__).resolve().parent
sys.path.insert(0, str(EVIDENCE.parent / "2026-12-02-tui-recovery-acceptance"))

import terminal_replay as native

START_WINDOW = """on run argv
tell application "Terminal"
  activate
  set priorWindows to {}
  repeat with w in windows
    try
      set end of priorWindows to id of w
    end try
  end repeat
  set t to do script ("exec /bin/sh " & quoted form of (item 1 of argv))
  set number of columns of t to 96
  set number of rows of t to 28
  set ident to tty of t
  repeat 25 times
    repeat with w in windows
      try
        set windowID to id of w
        if windowID is not in priorWindows then
          repeat with candidate in tabs of w
            if tty of candidate is ident then return (windowID as text) & "|" & ident
          end repeat
        end if
      end try
    end repeat
    delay 0.1
  end repeat
end tell
error "Terminal could not locate the fixture TTY"
end run"""

FRONTMOST_APP = 'ObjC.import("AppKit"); ObjC.unwrap($.NSWorkspace.sharedWorkspace.frontmostApplication.bundleIdentifier)'
RESTORE_APP = """function run(argv) {
  ObjC.import('AppKit');
  const app = $.NSRunningApplication.runningApplicationsWithBundleIdentifier(argv[0]).firstObject;
  app.activateWithOptions(2);
}"""

SET_FONT = """on run argv
set targetTty to item 1 of argv
tell application "Terminal"
  repeat with w in windows
    try
      repeat with t in tabs of w
        if tty of t is targetTty and busy of t then
          set font name of t to "FiraCode-Regular"
          return font name of t
        end if
      end repeat
    end try
  end repeat
end tell
error "Could not set Fira Code on the fixture TTY"
end run"""


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("pair", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--case", choices=("all", "basic", "goal"), default="all")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)

    native.START_WINDOW = START_WINDOW
    osascript = native.osa

    def after_resize(script, *parameters):
        if script == START_WINDOW:
            front = subprocess.check_output(
                ["osascript", "-l", "JavaScript", "-e", FRONTMOST_APP],
                text=True,
                timeout=5,
            ).strip()
            try:
                return osascript(script, *parameters)
            finally:
                if front and front != "com.apple.Terminal":
                    subprocess.run(
                        ["osascript", "-l", "JavaScript", "-", front],
                        input=RESTORE_APP,
                        text=True,
                        check=True,
                        timeout=5,
                    )
        result = osascript(script, *parameters)
        if "set number of rows of t to (item 3" in script:
            time.sleep(0.35)
        return result

    native.osa = after_resize
    with (
        tempfile.TemporaryDirectory(prefix="aster-terminal-font-") as font_root,
        native.ThreadingHTTPServer(("127.0.0.1", 0), native.Fixture) as server,
    ):
        native.REPO = Path(font_root)
        font = native.REPO / "scripts" / "terminal-fira-code.applescript"
        font.parent.mkdir()
        font.write_text(SET_FONT, encoding="utf-8")
        server.child_started = threading.Event()
        server.release_child = threading.Event()
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            native.visual(args.pair.resolve(), server, args.case, args.output, True, goal_status_rows=36)
        finally:
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    main()
