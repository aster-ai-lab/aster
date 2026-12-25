"""Drive the unmodified interactive TUI over a Unix PTY in a disposable home."""
import fcntl
import os
import re
import select
import signal
import struct
import subprocess
import termios
import time

from replay import CHUNKS


def terminal_turn(client, directory, env):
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
    expected = "".join(CHUNKS).strip().encode()
    try:
        while time.monotonic() < deadline and len(received) < 4 * 1024 * 1024:
            if not select.select([master], [], [], 0.25)[0]:
                if proc.poll() is not None:
                    break
                continue
            data = os.read(master, 65536)
            if not data:
                break
            received.extend(data)
            if b"\x1b[6n" in data:
                os.write(master, b"\x1b[1;1R")
            if b"\x1b[c" in data:
                os.write(master, b"\x1b[?1;2c")
            if expected in re.sub(rb"\x1b\[[0-9;:?]*[a-zA-Z]", b"", received):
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
