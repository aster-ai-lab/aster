"""Read synchronized KTUI frames during isolated K CLI tests."""
import os
import re
import select
import time
import unicodedata


START, END = b"\x1b[?2026h", b"\x1b[?2026l"
CSI = re.compile(r"\x1b\[([?;0-9]*)([A-Za-z])|([^\x1b]+)")


class Screen:
    """Apply KTUI's synchronized cell diffs, including bounds checks before clipping."""
    def __init__(self, master, rows, cols):
        self.master = master
        self.pending = b""
        self.grid = [[" "] * cols for _ in range(rows)]
        self.x = self.y = 0

    def paint(self, frame):
        text = frame.decode("utf-8")
        offset = 0
        while offset < len(text):
            token = CSI.match(text, offset)
            if token is None:
                raise AssertionError(f"Unexpected terminal output at character {offset}")
            offset = token.end()
            args, operation, run = token.groups()
            if operation == "H":
                y, x = (int(p) - 1 for p in args.split(";"))
                if not (0 <= y < len(self.grid) and 0 <= x < len(self.grid[y])):
                    raise AssertionError(f"Cursor outside PTY at {args}")
                self.y, self.x = y, x
            elif run:
                for char in run:
                    if unicodedata.combining(char):
                        continue
                    width = 2 if unicodedata.east_asian_width(char) in "WF" else 1
                    row = self.grid[self.y]
                    if self.x + width > len(row):
                        raise AssertionError(f"Write outside PTY at {self.y + 1};{self.x + 1}")
                    row[self.x:self.x + width] = [char] + [""] * (width - 1)
                    self.x += width
            elif operation not in ("m", "h", "l"):
                raise AssertionError(f"Unexpected KTUI control {operation}")
        return "\n".join("".join(row).rstrip() for row in self.grid)

    def observe(self, keys, *markers):
        if keys:
            os.write(self.master, keys.encode())
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            if END in self.pending:
                data, _, self.pending = self.pending.partition(END)
                _, start, frame = data.partition(START)
                if not start or START in frame:
                    raise AssertionError("Missing or nested frame")
                screen = self.paint(frame)
                if all(text in screen for text in markers):
                    return screen
            elif select.select([self.master], [], [], .1)[0]:
                self.pending += os.read(self.master, 65536)
        raise AssertionError(f"Timed out waiting for {markers}")


def viewport(data, rows, cols):
    """Read the last complete frame after entering the current alternate screen."""
    cells = Screen(None, rows, cols)
    output = ""
    for part in data.rpartition(b"\x1b[?1049h")[2].split(START)[1:]:
        frame, end, _ = part.partition(END)
        if end:
            output = cells.paint(frame)
    return output.encode()
