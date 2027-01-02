#!/usr/bin/env python3
"""Non-intrusive (zero focus steal, zero mouse hijack) Aster TUI visual harness.

Control plane: direct PTY master fd -> aster process (keys, paste, SIGWINCH).
Visual plane:  PTY output mirrored to a background Terminal.app window opened via
               AppleScript without `activate`, captured strictly via
               `agent-desktop screenshot --app Terminal --window-id <id>` (default
               strict headless mode — NEVER `--headed`, NEVER `focus-window`).
"""

from __future__ import annotations

import fcntl
import json
import os
import pty
import re
import select
import shutil
import signal
import struct
import subprocess
import tempfile
import termios
import threading
import time
from pathlib import Path
from typing import Any


AGENT_DESKTOP = shutil.which("agent-desktop") or "/Users/roylin/.local/node24/bin/agent-desktop"

# Strip mouse-reporting, focus-event, and OSC title sequences before mirroring to Terminal.app
# so user mouse movement never echoes `^[[<35;...M` and our unique window title marker stays stable.
_STRIP_MIRROR_SEQS = re.compile(
    rb"\x1b\[\?(?:1000|1002|1003|1004|1006|1015)(?:;(?:1000|1002|1003|1004|1006|1015))*h"
    rb"|\x1b\][02];[^\x07\x1b]*(?:\x07|\x1b\\)"
)


def _run_ad(*args: str, timeout: int = 30) -> dict[str, Any]:
    res = subprocess.run([AGENT_DESKTOP, *args], capture_output=True, text=True, timeout=timeout, check=False)
    if not res.stdout.strip():
        raise RuntimeError(f"agent-desktop {' '.join(args)} returned empty stdout; stderr={res.stderr.strip()}")
    payload = json.loads(res.stdout)
    if res.returncode != 0 or not payload.get("ok", True):
        err = payload.get("error", {})
        raise RuntimeError(f"agent-desktop {' '.join(args)} failed: {err.get('code')}: {err.get('message')}")
    return payload


def get_frontmost_window() -> tuple[str | None, int | None]:
    """Return (window_id, pid) of the currently focused OS window without altering focus."""
    res = subprocess.run([AGENT_DESKTOP, "list-windows"], capture_output=True, text=True, timeout=15, check=False)
    if res.returncode != 0 or not res.stdout.strip():
        return None, None
    data = json.loads(res.stdout).get("data") or []
    for w in data:
        if w.get("is_focused"):
            return str(w.get("id")), int(w["pid"]) if w.get("pid") is not None else None
    return None, None


def get_frontmost_window_id() -> str | None:
    wid, _ = get_frontmost_window()
    return wid


class NonIntrusiveTuiSession:
    """Drives Aster TUI over a real PTY while mirroring frames to an unfocused Terminal window."""

    def __init__(
        self,
        aster_bin: Path,
        acp_bin: Path,
        work_dir: Path,
        config_path: Path,
        *,
        rows: int = 36,
        cols: int = 120,
        extra_args: list[str] | None = None,
        extra_env: dict[str, str] | None = None,
    ) -> None:
        self.aster_bin = aster_bin
        self.acp_bin = acp_bin
        self.work_dir = work_dir
        self.config_path = config_path
        self.rows = rows
        self.cols = cols
        self.extra_args = extra_args or []
        self.extra_env = extra_env or {}

        self._tmp = Path(tempfile.mkdtemp(prefix="aster-tui-mirror-"))
        self.mirror_log = self._tmp / "mirror.tty"
        self.mirror_log.write_bytes(b"")
        self.marker = f"ASTER_TUI_MIRROR_{os.getpid()}_{int(time.time() * 1000)}"
        self.window_id: str | None = None
        self.terminal_win_num: int | None = None
        self.frontmost_before: str | None = None

        self.master_fd: int = -1
        self.slave_fd: int = -1
        self.proc: subprocess.Popen | None = None
        self._buf = bytearray()
        self._buf_lock = threading.Lock()
        self._last_rx = time.monotonic()
        self._stop = threading.Event()
        self._reader_thread: threading.Thread | None = None

    def start(self) -> None:
        self.frontmost_before, prev_pid = get_frontmost_window()

        # 1. Open background Terminal.app mirror window WITHOUT calling `activate`
        mirror_sh = self._tmp / "mirror.sh"
        mirror_sh.write_text(
            "#!/bin/sh\n"
            f"printf '\\033]0;{self.marker}\\007'\n"
            f"stty -echo rows {self.rows} cols {self.cols} 2>/dev/null || true\n"
            f"exec tail -n +1 -f '{self.mirror_log}'\n",
            encoding="utf-8",
        )
        os.chmod(mirror_sh, 0o755)
        # Ensure Terminal.app is running in background (-gj = background, don't bring to front)
        subprocess.run(["open", "-gj", "-a", "Terminal"], check=False, capture_output=True)
        time.sleep(0.4)
        applescript = f'''
        tell application "Terminal"
            do script "sh {mirror_sh}"
            set winId to id of window 1
            set number of rows of window 1 to {self.rows}
            set number of columns of window 1 to {self.cols}
            return winId
        end tell
        '''
        out = subprocess.check_output(["osascript", "-e", applescript], text=True).strip()
        try:
            self.terminal_win_num = int(out)
        except ValueError:
            self.terminal_win_num = None

        # If `do script` momentarily raised Terminal, immediately return focus to the user's app
        # by PID before any test steps or screenshots run, so the mirror stays strictly in the background.
        if prev_pid is not None:
            subprocess.run(
                [
                    "osascript",
                    "-e",
                    f'tell application "System Events" to set frontmost of (first process whose unix id is {prev_pid}) to true',
                ],
                capture_output=True,
                check=False,
            )
            time.sleep(0.25)

        # Bind the Terminal window via agent-desktop list-windows (strict headless!)
        deadline = time.monotonic() + 10.0
        while time.monotonic() < deadline:
            wins = _run_ad("list-windows", "--app", "Terminal").get("data") or []
            for w in wins:
                if self.marker in str(w.get("title", "")):
                    self.window_id = str(w["id"])
                    break
            if self.window_id:
                break
            time.sleep(0.25)
        if not self.window_id:
            raise RuntimeError(f"Failed to bind background Terminal window with marker {self.marker}")

        # 2. Launch aster in our controlled PTY
        self.master_fd, self.slave_fd = pty.openpty()
        self._set_winsize(self.rows, self.cols)

        env = os.environ.copy()
        env.update({
            "TERM": "xterm-256color",
            "COLORTERM": "truecolor",
            "ASTER_CONFIG": str(self.config_path),
            "ASTER_ACP_BINARY": str(self.acp_bin),
            "ASTER_DISABLE_GROK_ACCOUNT": "1",
            "ASTER_DISABLE_CURSOR_ACCOUNT": "1",
            "ASTER_DISABLE_CODEX_ACCOUNT": "1",
            "ASTER_DISABLE_QUARK_ACCOUNT": "1",
        })
        env.update(self.extra_env)

        cmd = [str(self.aster_bin), *self.extra_args]
        self.proc = subprocess.Popen(
            cmd,
            cwd=str(self.work_dir),
            stdin=self.slave_fd,
            stdout=self.slave_fd,
            stderr=self.slave_fd,
            env=env,
            close_fds=True,
            start_new_session=True,
        )
        os.close(self.slave_fd)
        self.slave_fd = -1

        self._reader_thread = threading.Thread(target=self._pump_pty, daemon=True)
        self._reader_thread.start()

    def _pump_pty(self) -> None:
        with self.mirror_log.open("ab", buffering=0) as sink:
            while not self._stop.is_set():
                r, _, _ = select.select([self.master_fd], [], [], 0.1)
                if not r:
                    continue
                try:
                    chunk = os.read(self.master_fd, 16384)
                except OSError:
                    break
                if not chunk:
                    break
                sink.write(_STRIP_MIRROR_SEQS.sub(b"", chunk))
                with self._buf_lock:
                    self._buf.extend(chunk)
                    self._last_rx = time.monotonic()

    def _set_winsize(self, rows: int, cols: int) -> None:
        fcntl.ioctl(self.master_fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))

    def resize(self, rows: int, cols: int) -> None:
        self.rows, self.cols = rows, cols
        # Resize Terminal.app FIRST (matching real terminal emulator order) so Terminal.app's
        # grid matches the new dimensions BEFORE aster receives SIGWINCH and repaints.
        if self.terminal_win_num is not None:
            script = (
                f'tell application "Terminal"\n'
                f'  set w to (first window whose id is {self.terminal_win_num})\n'
                f'  set number of rows of w to {rows}\n'
                f'  set number of columns of w to {cols}\n'
                f'end tell'
            )
            subprocess.run(["osascript", "-e", script], capture_output=True, check=False)
            time.sleep(0.25)
        self._set_winsize(rows, cols)
        if self.proc and self.proc.poll() is None:
            try:
                os.killpg(os.getpgid(self.proc.pid), signal.SIGWINCH)
            except ProcessLookupError:
                pass
        time.sleep(0.4)

    def send(self, data: str | bytes) -> None:
        raw = data.encode("utf-8") if isinstance(data, str) else data
        os.write(self.master_fd, raw)

    def clear_buffer(self) -> None:
        with self._buf_lock:
            self._buf.clear()

    def recent_text(self, tail_bytes: int = 32768) -> str:
        with self._buf_lock:
            return bytes(self._buf[-tail_bytes:]).decode("utf-8", errors="replace")

    def recent_plain_text(self, tail_bytes: int = 32768) -> str:
        raw = self.recent_text(tail_bytes)
        raw = re.sub(r"\x1b\[\d+;\d+H", " ", raw)
        raw = re.sub(r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)", "", raw)
        raw = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", raw)
        return raw

    def wait_for(self, needle: str, timeout: float = 15.0) -> bool:
        deadline = time.monotonic() + timeout
        encoded = needle.encode("utf-8")
        while time.monotonic() < deadline:
            with self._buf_lock:
                if encoded in self._buf:
                    return True
            time.sleep(0.1)
        return False

    def wait_quiet(self, quiet_ms: int = 350, timeout: float = 8.0) -> None:
        deadline = time.monotonic() + timeout
        quiet_s = quiet_ms / 1000.0
        while time.monotonic() < deadline:
            with self._buf_lock:
                idle = time.monotonic() - self._last_rx
            if idle >= quiet_s:
                return
            time.sleep(0.05)

    def _rebind_window_id(self) -> None:
        wins = _run_ad("list-windows", "--app", "Terminal").get("data") or []
        for w in wins:
            if self.marker in str(w.get("title", "")):
                self.window_id = str(w["id"])
                return

    def screenshot(self, out_png: Path) -> dict[str, Any]:
        """Capture PNG via strict headless agent-desktop WITHOUT stealing focus or mouse."""
        if not self.window_id:
            raise RuntimeError("No bound window_id for screenshot")
        self.wait_quiet(350, timeout=5.0)
        out_png.parent.mkdir(parents=True, exist_ok=True)
        try:
            _run_ad("screenshot", "--app", "Terminal", "--window-id", self.window_id, str(out_png))
        except RuntimeError as exc:
            if "WINDOW_NOT_FOUND" not in str(exc):
                raise
            self._rebind_window_id()
            _run_ad("screenshot", "--app", "Terminal", "--window-id", self.window_id, str(out_png))
        front_now = get_frontmost_window_id()
        stole_focus = (front_now == self.window_id) and (self.frontmost_before != self.window_id)
        return {
            "png": str(out_png),
            "rows": self.rows,
            "cols": self.cols,
            "window_id": self.window_id,
            "stole_focus": stole_focus,
        }

    def close(self) -> None:
        self._stop.set()
        if self.proc and self.proc.poll() is None:
            try:
                self.send("/exit\r")
                self.proc.wait(timeout=2)
            except Exception:
                try:
                    os.killpg(os.getpgid(self.proc.pid), signal.SIGKILL)
                except Exception:
                    pass
        if self.master_fd >= 0:
            try:
                os.close(self.master_fd)
            except OSError:
                pass
            self.master_fd = -1
        if self.terminal_win_num is not None:
            script = (
                f'tell application "Terminal"\n'
                f'  try\n'
                f'    close (first window whose id is {self.terminal_win_num}) saving no\n'
                f'  end try\n'
                f'end tell'
            )
            subprocess.run(["osascript", "-e", script], capture_output=True, check=False)
        shutil.rmtree(self._tmp, ignore_errors=True)
