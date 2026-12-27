"""Drive the unmodified interactive TUI over a Unix PTY in a disposable home."""
import os
import re
import select
import signal
import struct
import subprocess
import time

from k_tui_screen import Screen
from replay import CHUNKS


def visible_reply(received, expected):
    # Inline KTUI draws only changed cells. A cursor move over an empty cell
    # preserves a space that cannot be reconstructed by deleting ANSI bytes.
    _, title, inline = received.partition(b"\x1b]0;aster\x07")
    if not title:
        return expected in re.sub(rb"\x1b\[[0-9;:?]*[a-zA-Z]", b"", received)
    # A PTY read can end inside a control or a multi-byte character. The
    # cursor position after a paint delimits a complete sequence of cells.
    end = 0
    for cursor in re.finditer(rb"\x1b\[[0-9]+;[0-9]+H", inline):
        end = cursor.end()
    if not end:
        return False
    return expected in Screen(None, 40, 140).paint(inline[:end]).encode()


def terminal_turn(client, directory, env):
    import errno
    import fcntl
    import termios

    prompt = "Say hello"
    master, slave = os.openpty()
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 140, 0, 0))
        env.update(TERM="xterm-256color", LANG="en_US.UTF-8",
                   ASTER_HOME=str(directory), GROK_HOME=str(directory))
        proc = subprocess.Popen([client, "--no-alt-screen", prompt], stdin=slave, stdout=slave,
                                stderr=slave, env=env, cwd=directory, start_new_session=True)
    except BaseException:
        os.close(master)
        raise
    finally:
        os.close(slave)
    received = bytearray()
    deadline = time.monotonic() + 35
    closing = False
    expected = "".join(CHUNKS).strip().encode()
    try:
        while time.monotonic() < deadline and len(received) < 4 * 1024 * 1024:
            if not select.select([master], [], [], 0.25)[0]:
                if proc.poll() is not None:
                    break
                continue
            try:
                data = os.read(master, 65536)
            except OSError as exc:
                if closing and exc.errno == errno.EIO:
                    break
                raise
            if not data:
                break
            received.extend(data)
            if b"\x1b[6n" in data:
                os.write(master, b"\x1b[1;1R")
            if b"\x1b[c" in data:
                os.write(master, b"\x1b[?1;2c")
            if not closing and visible_reply(received, expected):
                if b"\x1b]0;aster\x07" not in received:
                    return prompt
                if not visible_reply(received, b"Ctrl+C exit"):
                    continue
                # Closing the PTY can strand the separate ACP process while
                # it is still indexing. Request a normal exit at the idle prompt.
                os.write(master, b"/exit\r")
                closing = True
        if closing:
            if proc.wait(timeout=3) != 0:
                raise ValueError("Interactive client did not exit cleanly")
            return prompt
        raise ValueError("Expected synthetic reply did not appear in the interactive TUI")
    finally:
        os.close(master)
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGTERM)
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait()
