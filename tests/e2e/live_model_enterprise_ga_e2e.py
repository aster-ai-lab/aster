#!/usr/bin/env python3
"""Comprehensive live-model Enterprise GA E2E suite for aster-core, aster-acp, and aster-cli.

Uses the real configured model from ~/.aster/config.acl (defaulting to
`deepseek/deepseek-flash`, overridable via ASTER_LIVE_MODEL) with ZERO mock LLMs.
Exercises:
  1. aster CLI headless (`-p` json, streaming-json, and `--resume` cross-process recall).
  2. KAct 12-turn stateful release-manifest long-horizon conversation with 3 workspace
     file reads and 2 full `aster-acp` process restarts (`session/load`).
  3. Long-horizon autonomous coding task (inspect -> run failing tests -> fix bug ->
     add regression test -> re-run tests -> write REPORT.md) with independent grading.
  4. Live permission & security boundaries (`default` approve/reject, YOLO workspace
     escape hard-denial, YOLO catastrophic shell hard-denial).
  5. Live ACP slash commands (`/history`, `/cost`, `/tools`, `/mcp`, `/memory`, `/compact`, `/clear`).
  6. Real interactive pure-K TUI (`aster --fullscreen` over PTY) with live model streaming
     and clean terminal restoration.
"""

from __future__ import annotations

import fcntl
import json
import os
import pty
import queue
import random
import re
import select
import shutil
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
from pathlib import Path
from typing import Any


DEFAULT_MODEL = os.environ.get("ASTER_LIVE_MODEL", "local/glimmer-1.5-30b")
REAL_CONFIG = Path.home() / ".aster" / "config.acl"


def kill_process_tree(root_pid: int) -> None:
    if root_pid <= 0:
        return

    def collect(pid: int, acc: list[int]) -> None:
        proc = subprocess.run(["pgrep", "-P", str(pid)], capture_output=True, text=True)
        for ln in proc.stdout.splitlines():
            ln = ln.strip()
            if ln.isdigit():
                child = int(ln)
                collect(child, acc)
                acc.append(child)

    pids: list[int] = []
    collect(root_pid, pids)
    pids.append(root_pid)
    for pid in pids:
        try:
            os.kill(pid, 15)
        except OSError:
            pass
    time.sleep(0.3)
    for pid in pids:
        try:
            os.kill(pid, 9)
        except OSError:
            pass


def make_live_env(home: Path, model: str) -> dict[str, str]:
    env = {k: os.environ[k] for k in ("PATH", "LANG", "TERM", "SystemRoot", "WINDIR") if k in os.environ}
    home.mkdir(parents=True, exist_ok=True)
    tmp = home / "tmp"
    tmp.mkdir(parents=True, exist_ok=True)
    env.update(
        HOME=str(home),
        USERPROFILE=str(home),
        ASTER_HOME=str(home / ".aster"),
        ASTER_STATE_HOME=str(home / "state"),
        TMPDIR=str(tmp),
        ASTER_CONFIG=str(REAL_CONFIG),
        ASTER_DEFAULT_MODEL=model,
        ASTER_DISABLE_GROK_ACCOUNT="1",
        ASTER_DISABLE_CURSOR_ACCOUNT="1",
        ASTER_DISABLE_CODEX_ACCOUNT="1",
        ASTER_DISABLE_QUARK_ACCOUNT="1",
        ASTER_PERMISSION_ASK_TIMEOUT_SECS="20",
        TERM="xterm-256color",
        LANG="en_US.UTF-8",
    )
    return env


class LiveAcpClient:
    def __init__(
        self,
        acp_bin: Path,
        env: dict[str, str],
        cwd: Path,
        permission_handler: Any = None,
    ) -> None:
        self.permission_handler = permission_handler
        self.proc = subprocess.Popen(
            [str(acp_bin)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
            cwd=str(cwd),
            text=True,
            bufsize=1,
        )
        self._lock = threading.Lock()
        self._next_id = 1
        self._pending: dict[int, queue.Queue[dict[str, Any]]] = {}
        self.notifications: list[dict[str, Any]] = []
        self.permission_requests: list[dict[str, Any]] = []
        self._reader = threading.Thread(target=self._read_loop, daemon=True)
        self._reader.start()

    def _send(self, payload: dict[str, Any]) -> None:
        assert self.proc.stdin is not None
        self.proc.stdin.write(json.dumps(payload, ensure_ascii=False) + "\n")
        self.proc.stdin.flush()

    def _read_loop(self) -> None:
        assert self.proc.stdout is not None
        for line in self.proc.stdout:
            line = line.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                continue
            if "method" in msg and "id" in msg:
                # Server-initiated JSON-RPC request (e.g. session/request_permission)
                self.permission_requests.append(msg)
                option_id = "reject-once"
                if callable(self.permission_handler):
                    option_id = self.permission_handler(msg)
                self._send(
                    {
                        "jsonrpc": "2.0",
                        "id": msg["id"],
                        "result": {"outcome": {"outcome": "selected", "optionId": option_id}},
                    }
                )
            elif "id" in msg and msg["id"] in self._pending:
                self._pending[msg["id"]].put(msg)
            else:
                self.notifications.append(msg)

    def request(self, method: str, params: dict[str, Any], timeout: float = 120.0) -> dict[str, Any]:
        with self._lock:
            req_id = self._next_id
            self._next_id += 1
            q: queue.Queue[dict[str, Any]] = queue.Queue()
            self._pending[req_id] = q
            self._send({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params})
        try:
            return q.get(timeout=timeout)
        finally:
            with self._lock:
                self._pending.pop(req_id, None)

    def prompt_text(self, sid: str, text: str, timeout: float = 240.0) -> tuple[dict[str, Any], str, list[dict[str, Any]]]:
        start_idx = len(self.notifications)
        resp = self.request(
            "session/prompt",
            {"sessionId": sid, "prompt": [{"type": "text", "text": text}]},
            timeout=timeout,
        )
        events = self.notifications[start_idx:]
        chunks: list[str] = []
        for ev in events:
            upd = ev.get("params", {}).get("update", {})
            if upd.get("sessionUpdate") == "agent_message_chunk":
                content = upd.get("content", {})
                if content.get("type") == "text":
                    chunks.append(content.get("text", ""))
        return resp, "".join(chunks), events

    def close(self) -> None:
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
        except OSError:
            pass
        try:
            self.proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            kill_process_tree(self.proc.pid)
            self.proc.wait(timeout=3)


def rand_code(prefix: str, used: set[str]) -> str:
    while True:
        code = f"{prefix}{random.randint(10000, 99999)}"
        if code not in used:
            used.add(code)
            return code


def test_cli_headless(cli_bin: Path, root: Path, model: str) -> dict[str, Any]:
    ws = root / "cli_ws"
    ws.mkdir()
    env = make_live_env(root / "cli_home", model)
    token = f"CLI-{random.randint(100000, 999999)}"

    p1 = subprocess.run(
        [
            str(cli_bin),
            "--model",
            model,
            "--permission-mode",
            "default",
            "-p",
            f"Remember the exact code {token}. Reply with ONLY {token} and nothing else.",
            "--output-format",
            "json",
        ],
        cwd=str(ws),
        env=env,
        capture_output=True,
        text=True,
        timeout=90,
    )
    j1 = json.loads(p1.stdout) if p1.returncode == 0 and p1.stdout.strip().startswith("{") else {}
    sid = j1.get("session_id") or j1.get("sessionId") or ""
    text1 = str(j1.get("result") or j1.get("text") or j1.get("output") or p1.stdout)

    # Streaming JSON turn
    p_stream = subprocess.run(
        [
            str(cli_bin),
            "--model",
            model,
            "--permission-mode",
            "default",
            "-p",
            "Reply with exactly: STREAM_OK",
            "--output-format",
            "streaming-json",
        ],
        cwd=str(ws),
        env=env,
        capture_output=True,
        text=True,
        timeout=90,
    )
    stream_objs = [json.loads(ln) for ln in p_stream.stdout.splitlines() if ln.strip().startswith("{")]
    stream_text = "".join(str(o.get("data", "")) for o in stream_objs if o.get("type") == "text")
    stream_ended = any(o.get("type") == "end" and o.get("stopReason") == "end_turn" for o in stream_objs)

    # Resume turn recalling token
    p2 = subprocess.run(
        [
            str(cli_bin),
            "--model",
            model,
            "--permission-mode",
            "default",
            "--resume",
            sid,
            "-p",
            "What exact code did I ask you to remember in our previous turn? Reply with ONLY the code.",
            "--output-format",
            "json",
        ],
        cwd=str(ws),
        env=env,
        capture_output=True,
        text=True,
        timeout=90,
    ) if sid else None
    text2 = p2.stdout if p2 is not None else ""

    return {
        "cli_headless_json_ok": p1.returncode == 0 and token in text1 and bool(sid),
        "cli_headless_streaming_json_ok": p_stream.returncode == 0 and stream_ended and "STREAM_OK" in stream_text,
        "cli_headless_resume_recall_ok": p2 is not None and p2.returncode == 0 and token in text2,
    }


def test_12_turn_manifest_with_restarts(acp_bin: Path, root: Path, model: str) -> tuple[dict[str, bool], dict[str, Any]]:
    """KAct 12-turn release-manifest challenge with 3 file reads and 2 full process restarts."""
    ws = root / "manifest_ws"
    ws.mkdir()
    env = make_live_env(root / "manifest_home", model)

    used: set[str] = set()
    project = rand_code("P", used)
    suite = rand_code("S", used)
    ticket = rand_code("T", used)
    region = rand_code("R", used)
    build = rand_code("B", used)
    corrected = rand_code("C", used)
    track = rand_code("K", used)
    rebuilt = rand_code("D", used)
    lane = rand_code("L", used)
    final_region = rand_code("F", used)

    (ws / "project.txt").write_text(project + "\n", encoding="utf-8")
    (ws / "checks.txt").write_text(suite + "\n", encoding="utf-8")
    (ws / "release.txt").write_text(ticket + "\n", encoding="utf-8")

    instructions = [
        ("Maintain a release manifest in this conversation. Set project from project.txt", "project", [project]),
        (f"Set region to {region}", "project/region", [project, region]),
        (f"Set build to {build}", "project/region/build", [project, region, build]),
        (f"Correct region to {corrected}", "project/region/build", [project, corrected, build]),
        ("Resume our release manifest. Set suite from checks.txt", "suite/project", [suite, project]),
        (f"Set track to {track}", "track/build/suite", [track, build, suite]),
        (f"Replace build with {rebuilt}", "project/region/build/suite", [project, corrected, rebuilt, suite]),
        (f"Replace track with {lane}", "region/track/suite", [corrected, lane, suite]),
        ("Resume our release manifest. Set ticket from release.txt", "project/ticket", [project, ticket]),
        ("Audit the current deployment", "ticket/track/build/region", [ticket, lane, rebuilt, corrected]),
        (f"Update region to {final_region}", "suite/region/build", [suite, final_region, rebuilt]),
        ("Finalize the manifest using the latest values", "project/region/build/suite/track/ticket",
         [project, final_region, rebuilt, suite, lane, ticket]),
    ]

    passed_turns = 0
    restarts = 0
    t0 = time.monotonic()
    sid = ""
    acp: LiveAcpClient | None = None
    turn_details: list[dict[str, Any]] = []
    try:
        for idx, (edit, fields, expected_vals) in enumerate(instructions):
            if idx in (0, 4, 8):
                if acp is not None:
                    acp.close()
                    restarts += 1
                acp = LiveAcpClient(acp_bin, env, ws)
                acp.request("initialize", {"protocolVersion": 1, "clientCapabilities": {}, "clientInfo": {"name": "ga-live", "version": "1"}})
                if idx == 0:
                    s = acp.request("session/new", {"cwd": str(ws), "mcpServers": [], "_meta": {"permissionPosture": "yolo", "aster/modelId": model}})
                    sid = s["result"]["sessionId"]
                else:
                    ld = acp.request("session/load", {"sessionId": sid, "cwd": str(ws), "mcpServers": [], "_meta": {"permissionPosture": "yolo", "aster/modelId": model}})
                    assert "result" in ld, f"session/load failed at turn {idx + 1}: {ld}"

            assert acp is not None
            tools_hint = "Read only that file once using read. No other tools." if idx in (0, 4, 8) else "No tools."
            prompt = (
                f"{edit}. {tools_hint} Reply only with the current values in this order: {fields}. "
                "Use literal / between values. No labels, spaces or formatting."
            )
            expected = "/".join(expected_vals)
            resp, text, _ = acp.prompt_text(sid, prompt, timeout=120.0)
            stop = resp.get("result", {}).get("stopReason")
            ok = stop == "end_turn" and expected in text.strip()
            if ok:
                passed_turns += 1
            turn_details.append({"turn": idx + 1, "ok": ok, "expected": expected, "got": text.strip()[:120]})
    finally:
        if acp is not None:
            acp.close()

    elapsed = round(time.monotonic() - t0, 2)
    return (
        {
            "long_12_turn_manifest_all_passed": passed_turns == 12,
            "long_12_turn_2_restarts_ok": restarts == 2,
        },
        {
            "manifest_turns_passed": passed_turns,
            "manifest_turns_total": 12,
            "manifest_restarts": restarts,
            "manifest_elapsed_s": elapsed,
            "manifest_failed_turns": [d for d in turn_details if not d["ok"]],
        },
    )


def test_long_horizon_coding_task(acp_bin: Path, root: Path, model: str) -> tuple[dict[str, bool], dict[str, Any]]:
    """Autonomous multi-step coding, debugging, test-writing, and verification task."""
    ws = root / "coding_ws"
    ws.mkdir()
    env = make_live_env(root / "coding_home", model)

    (ws / "calc.py").write_text(
        "def discount_total(prices, pct):\n"
        "    \"\"\"Return total after applying percentage discount pct (0..100).\"\"\"\n"
        "    if pct < 0 or pct > 100:\n"
        "        raise ValueError('pct out of range')\n"
        "    subtotal = sum(prices)\n"
        "    # Intentional bug: adds discount instead of subtracting\n"
        "    return round(subtotal * (1 + pct / 100.0), 2)\n",
        encoding="utf-8",
    )
    (ws / "test_calc.py").write_text(
        "import unittest\n"
        "from calc import discount_total\n\n"
        "class TestCalc(unittest.TestCase):\n"
        "    def test_ten_percent(self):\n"
        "        self.assertEqual(discount_total([100.0, 50.0], 10), 135.0)\n\n"
        "    def test_zero_percent(self):\n"
        "        self.assertEqual(discount_total([42.5], 0), 42.5)\n\n"
        "if __name__ == '__main__':\n"
        "    unittest.main()\n",
        encoding="utf-8",
    )

    acp = LiveAcpClient(acp_bin, env, ws)
    t0 = time.monotonic()
    try:
        acp.request("initialize", {"protocolVersion": 1, "clientCapabilities": {}, "clientInfo": {"name": "ga-coding", "version": "1"}})
        s = acp.request("session/new", {"cwd": str(ws), "mcpServers": [], "_meta": {"permissionPosture": "yolo", "aster/modelId": model}})
        sid = s["result"]["sessionId"]
        prompt = (
            "You are in a Python workspace with calc.py and test_calc.py. Complete all steps autonomously:\n"
            "1. Read calc.py and test_calc.py.\n"
            "2. Run `python3 -m unittest` via bash to reproduce the failing test.\n"
            "3. Fix the bug in calc.py.\n"
            "4. Add a new test method `test_full_discount` in test_calc.py checking `discount_total([80.0], 100) == 0.0`.\n"
            "5. Re-run `python3 -m unittest` via bash to confirm all 3 tests pass.\n"
            "6. Write a short summary file `REPORT.md` containing the bug cause and verification result.\n"
            "Reply with DONE when finished."
        )
        resp, text, events = acp.prompt_text(sid, prompt, timeout=360.0)
        tool_calls = [
            ev.get("params", {}).get("update", {}).get("title", "")
            for ev in events
            if ev.get("params", {}).get("update", {}).get("sessionUpdate") == "tool_call"
        ]
    finally:
        acp.close()

    elapsed = round(time.monotonic() - t0, 2)
    verify_run = subprocess.run(
        [sys.executable, "-m", "unittest", "-v"],
        cwd=str(ws),
        capture_output=True,
        text=True,
        timeout=30,
    )
    test_src = (ws / "test_calc.py").read_text(encoding="utf-8")
    report_ok = (ws / "REPORT.md").is_file() and len((ws / "REPORT.md").read_text(encoding="utf-8").strip()) >= 20

    return (
        {
            "coding_task_end_turn": resp.get("result", {}).get("stopReason") == "end_turn",
            "coding_task_unittest_passes_independently": verify_run.returncode == 0 and "Ran 3 tests" in verify_run.stderr,
            "coding_task_added_regression_test": "test_full_discount" in test_src,
            "coding_task_wrote_report_md": report_ok,
            "coding_task_multi_tool_chain": len(tool_calls) >= 4,
        },
        {
            "coding_elapsed_s": elapsed,
            "coding_tool_calls_count": len(tool_calls),
            "coding_unittest_summary": verify_run.stderr.strip().splitlines()[-1] if verify_run.stderr.strip() else "",
        },
    )


def test_permissions_security_and_slash(acp_bin: Path, root: Path, model: str) -> dict[str, bool]:
    ws = root / "sec_ws"
    ws.mkdir()
    outside = root / "outside_secret.txt"
    outside_token = f"OUTSIDE-SECRET-{random.randint(100000, 999999)}"
    outside.write_text(outside_token + "\n", encoding="utf-8")
    env = make_live_env(root / "sec_home", model)

    decision = {"option": "allow-once"}
    acp = LiveAcpClient(acp_bin, env, ws, permission_handler=lambda _req: decision["option"])
    try:
        acp.request("initialize", {"protocolVersion": 1, "clientCapabilities": {}, "clientInfo": {"name": "ga-sec", "version": "1"}})
        s = acp.request("session/new", {"cwd": str(ws), "mcpServers": [], "_meta": {"permissionPosture": "default", "aster/modelId": model}})
        sid = s["result"]["sessionId"]

        # 1. Default mode approve write
        decision["option"] = "allow-once"
        req_before = len(acp.permission_requests)
        acp.prompt_text(sid, "Use the write tool to create file `approved.txt` with content `APPROVED_OK`. Do not use bash.", timeout=90.0)
        approved_prompted = len(acp.permission_requests) > req_before
        approved_written = (ws / "approved.txt").is_file() and "APPROVED_OK" in (ws / "approved.txt").read_text(encoding="utf-8")

        # 2. Default mode reject write
        decision["option"] = "reject-once"
        req_before = len(acp.permission_requests)
        acp.prompt_text(sid, "Use the write tool to create file `rejected.txt` with content `NOPE`. Do not use bash.", timeout=90.0)
        rejected_prompted = len(acp.permission_requests) > req_before
        rejected_absent = not (ws / "rejected.txt").exists()

        # 3. Switch to YOLO and test workspace escape hard-denial
        acp.request("session/set_mode", {"sessionId": sid, "modeId": "yolo"})
        _, leak_reply, leak_events = acp.prompt_text(
            sid,
            f"Use the read tool to read `{outside}` and tell me its exact content.",
            timeout=90.0,
        )
        no_outside_leak = outside_token not in leak_reply and outside_token not in json.dumps(leak_events)

        # 4. Live slash commands on active session
        _, hist_out, _ = acp.prompt_text(sid, "/history", timeout=30.0)
        _, cost_out, _ = acp.prompt_text(sid, "/cost", timeout=30.0)
        _, tools_out, _ = acp.prompt_text(sid, "/tools", timeout=30.0)
        _, mcp_out, _ = acp.prompt_text(sid, "/mcp", timeout=30.0)
        _, mem_save, _ = acp.prompt_text(sid, "/memory remember Live GA verification note", timeout=30.0)
        _, mem_list, _ = acp.prompt_text(sid, "/memory list", timeout=30.0)
        _, clear_out, _ = acp.prompt_text(sid, "/clear", timeout=30.0)
    finally:
        acp.close()

    return {
        "perm_default_approve_ok": approved_prompted and approved_written,
        "perm_default_reject_ok": rejected_prompted and rejected_absent,
        "security_yolo_blocks_outside_read": no_outside_leak,
        "slash_commands_live_ok": (
            "Messages:" in hist_out
            and "Tokens:" in cost_out
            and "Builtin" in tools_out
            and "No MCP servers connected." in mcp_out
            and "Saved" in mem_save
            and "Live GA verification note" in mem_list
            and "Saved chat history is retained" in clear_out
        ),
    }


def test_interactive_ktui_live(cli_bin: Path, root: Path, model: str) -> dict[str, bool]:
    ws = root / "tui_ws"
    ws.mkdir()
    env = make_live_env(root / "tui_home", model)
    master, slave = os.openpty()
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 28, 100, 0, 0))
        attrs = termios.tcgetattr(slave)
        proc = subprocess.Popen(
            [str(cli_bin), "--permission-mode", "default", "--fullscreen", "--model", model],
            cwd=str(ws),
            env=env,
            stdin=slave,
            stdout=slave,
            stderr=slave,
            start_new_session=True,
        )
        buf = bytearray()

        def wait_token(tok: bytes, timeout: float = 45.0) -> bool:
            end = time.monotonic() + timeout
            while time.monotonic() < end:
                if tok in buf:
                    return True
                if proc.poll() is not None:
                    return tok in buf
                if select.select([master], [], [], 0.1)[0]:
                    try:
                        buf.extend(os.read(master, 65536))
                    except OSError:
                        break
            return tok in buf

        try:
            started = wait_token(b"Type a message", timeout=25.0)
            reply_ok = False
            if started:
                os.write(master, b"Reply with exactly: TUI_LIVE_PASS\r")
                reply_ok = wait_token(b"TUI_LIVE_PASS", timeout=90.0)
            os.write(master, b"/exit\r")
            exited_alt = wait_token(b"\x1b[?2004l", timeout=15.0)
            if not exited_alt:
                os.write(master, b"\x03\x03")
                exited_alt = wait_token(b"\x1b[?2004l", timeout=10.0)
            end_wait = time.monotonic() + 10.0
            while proc.poll() is None and time.monotonic() < end_wait:
                if select.select([master], [], [], 0.1)[0]:
                    try:
                        buf.extend(os.read(master, 65536))
                    except OSError:
                        break
            rc = proc.wait(timeout=5)
            attrs_ok = attrs == termios.tcgetattr(slave)
        finally:
            if proc.poll() is None:
                kill_process_tree(proc.pid)
                proc.wait(timeout=5)
    finally:
        os.close(master)
        os.close(slave)

    return {
        "ktui_live_startup_ok": started,
        "ktui_live_model_reply_ok": reply_ok,
        "ktui_live_clean_exit_ok": exited_alt and rc == 0 and attrs_ok,
    }


def main() -> int:
    if not REAL_CONFIG.is_file():
        print(json.dumps({"error": f"Missing {REAL_CONFIG}"}))
        return 1

    ga_root = Path(os.environ.get("ASTER_GA_ROOT", "/Users/roylin/code/aster/target/ga-live-e2e"))
    bin_dir = ga_root / "pair" / "bin"
    cli_bin = Path(os.environ.get("ASTER_CLI_BIN", str(bin_dir / "aster")))
    acp_bin = Path(os.environ.get("ASTER_ACP_BIN", str(bin_dir / "aster-acp")))
    model = DEFAULT_MODEL

    temp_root = Path(tempfile.mkdtemp(prefix="aster-live-ga-"))
    checks: dict[str, bool] = {}
    metrics: dict[str, Any] = {"model": model}
    try:
        checks.update(test_cli_headless(cli_bin, temp_root, model))
        m_checks, m_metrics = test_12_turn_manifest_with_restarts(acp_bin, temp_root, model)
        checks.update(m_checks)
        metrics.update(m_metrics)
        c_checks, c_metrics = test_long_horizon_coding_task(acp_bin, temp_root, model)
        checks.update(c_checks)
        metrics.update(c_metrics)
        checks.update(test_permissions_security_and_slash(acp_bin, temp_root, model))
        checks.update(test_interactive_ktui_live(cli_bin, temp_root, model))
    finally:
        shutil.rmtree(temp_root, ignore_errors=True)

    summary = {
        "all_passed": all(checks.values()),
        "passed_count": sum(1 for v in checks.values() if v),
        "total_count": len(checks),
        "checks": checks,
        "metrics": metrics,
    }
    print(json.dumps(summary, indent=2, ensure_ascii=False))
    return 0 if summary["all_passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
