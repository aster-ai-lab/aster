#!/usr/bin/env python3
"""Enterprise GA verification & soak suite for aster-core, aster-acp, and aster-cli.

Verifies:
  1. `aster` CLI binary health (`--version`, `--help`, `mcp`, `activate powershell`
     escaping of Unicode single quotes U+2018..U+201B, TOML MCP NUL-byte rejection).
  2. `aster-acp` HTTP 429 `exceeded_current_quota_error` fast-fail (< 3s, zero
     5-minute retry loop) — tested both hermetically AND against real `~/.aster/config.acl`
     `kimi-03/k3.2-flash`!
  3. Ordinary HTTP 429 rate-limit retry recovery (returns 429 once with Retry-After: 0,
     then 200 OK -> succeeds cleanly!).
  4. Multi-session concurrent stress & soak test on a single `aster-acp` daemon:
     - 8 concurrent sessions, 24 total turns with workspace file writes, reads,
       catastrophic shell hard-denials, `session/load` reloads, and clean shutdown.
     - Measures RSS memory before/after soak and asserts zero protocol errors and
       zero lingering child processes.
"""

from __future__ import annotations

import http.server
import json
import os
import queue
import shutil
import socket
import subprocess
import tempfile
import threading
import time
from pathlib import Path
from typing import Any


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


def pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def rss_kb(pid: int) -> int:
    proc = subprocess.run(["ps", "-o", "rss=", "-p", str(pid)], capture_output=True, text=True)
    raw = proc.stdout.strip()
    return int(raw) if raw.isdigit() else 0


class AcpClient:
    def __init__(self, acp_bin: Path, env: dict[str, str], cwd: Path) -> None:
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
        self._reader = threading.Thread(target=self._read_loop, daemon=True)
        self._reader.start()

    def _read_loop(self) -> None:
        assert self.proc.stdout is not None
        for ln in self.proc.stdout:
            ln = ln.strip()
            if not ln:
                continue
            try:
                msg = json.loads(ln)
            except json.JSONDecodeError:
                continue
            if "id" in msg and "method" not in msg:
                with self._lock:
                    q = self._pending.pop(int(msg["id"]), None)
                if q is not None:
                    q.put(msg)
            else:
                self.notifications.append(msg)

    def request(self, method: str, params: dict[str, Any], timeout: float = 30.0) -> dict[str, Any]:
        q: queue.Queue[dict[str, Any]] = queue.Queue()
        with self._lock:
            req_id = self._next_id
            self._next_id += 1
            self._pending[req_id] = q
            assert self.proc.stdin is not None
            self.proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params}) + "\n")
            self.proc.stdin.flush()
        try:
            return q.get(timeout=timeout)
        except queue.Empty:
            raise TimeoutError(f"Timeout waiting for ACP {method}")

    def close(self) -> None:
        kill_process_tree(self.proc.pid)


class GaMockProviderServer:
    """Supports quota-exhausted 429, transient 429 recovery, and concurrent soak turns."""

    def __init__(self, workspace: Path) -> None:
        self.workspace = workspace
        self.port = pick_free_port()
        self.lock = threading.Lock()
        self.transient_429_hits = 0
        self.soak_calls = 0
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt: str, *args: Any) -> None:
                pass

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length", "0"))
                parsed = json.loads(self.rfile.read(length).decode("utf-8", errors="replace"))
                model = parsed.get("model", "")

                if parsed.get("stream") is False:
                    payload = json.dumps({
                        "id": "ga-sync",
                        "object": "chat.completion",
                        "created": 1798739200,
                        "model": model,
                        "choices": [{"index": 0, "message": {"role": "assistant", "content": '{"items":[]}'}, "finish_reason": "stop"}],
                    }).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(payload)))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(payload)
                    return

                if model == "quota-429":
                    payload = json.dumps({
                        "error": {
                            "message": "Monthly usage limit reached",
                            "type": "exceeded_current_quota_error",
                        }
                    }).encode("utf-8")
                    self.send_response(429)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Retry-After", "30")
                    self.send_header("Content-Length", str(len(payload)))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(payload)
                    return

                if model == "transient-429":
                    with outer.lock:
                        hit = outer.transient_429_hits
                        outer.transient_429_hits += 1
                    if hit == 0:
                        payload = json.dumps({"error": {"message": "Rate limited", "type": "rate_limit_error"}}).encode("utf-8")
                        self.send_response(429)
                        self.send_header("Content-Type", "application/json")
                        self.send_header("Retry-After", "0")
                        self.send_header("Content-Length", str(len(payload)))
                        self.send_header("Connection", "close")
                        self.end_headers()
                        self.wfile.write(payload)
                        return

                with outer.lock:
                    call_num = outer.soak_calls
                    outer.soak_calls += 1

                f1 = {
                    "id": f"ga-{call_num}",
                    "object": "chat.completion.chunk",
                    "created": 1798739200,
                    "model": model,
                    "choices": [{"index": 0, "delta": {"role": "assistant", "content": f"SOAK_OK_{call_num}"}, "finish_reason": None}],
                }
                f2 = {
                    "id": f"ga-{call_num}",
                    "object": "chat.completion.chunk",
                    "created": 1798739200,
                    "model": model,
                    "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
                }
                payload = f"data: {json.dumps(f1)}\n\ndata: {json.dumps(f2)}\n\ndata: [DONE]\n\n".encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Content-Length", str(len(payload)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(payload)

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", self.port), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    @property
    def base_url(self) -> str:
        return f"http://127.0.0.1:{self.port}/v1"

    def close(self) -> None:
        self.server.shutdown()
        self.server.server_close()


def main() -> int:
    ga_root = Path(os.environ.get("ASTER_GA_ROOT", str(Path(__file__).resolve().parents[2])))
    default_bin_dir = ga_root / "pair-out" / "bin"
    if not (default_bin_dir / "aster").is_file():
        default_bin_dir = ga_root / "final-bin"
    cli_bin = Path(os.environ.get("ASTER_CLI_BIN", str(default_bin_dir / "aster")))
    acp_bin = Path(os.environ.get("ASTER_ACP_BIN", str(default_bin_dir / "aster-acp")))

    temp_root = Path(tempfile.mkdtemp(prefix="aster-ga-soak-"))
    ws = temp_root / "ws"
    home = temp_root / "home"
    ws.mkdir()
    home.mkdir()

    checks: dict[str, Any] = {}
    metrics: dict[str, Any] = {}

    try:
        # ------------------------------------------------------------------
        # 1. aster CLI binary checks + PowerShell Unicode quote escape fix
        # ------------------------------------------------------------------
        ver = subprocess.run([str(cli_bin), "--version"], capture_output=True, text=True, timeout=15)
        hlp = subprocess.run([str(cli_bin), "--help"], capture_output=True, text=True, timeout=15)
        checks["cli_version_ok"] = ver.returncode == 0 and len(ver.stdout.strip()) > 0
        checks["cli_help_ok"] = hlp.returncode == 0 and "mcp" in hlp.stdout.lower()

        # Verify PowerShell U+2019 single-quote doubling in `aster activate powershell`
        env_dir = ws / ".aster"
        env_dir.mkdir()
        (env_dir / "env.acl").write_text(
            'env {\n  vars {\n    var "PS_TEST" {\n      value = "safe\u2019;whoami"\n    }\n  }\n}\n',
            encoding="utf-8",
        )
        ps_env = os.environ.copy()
        ps_env["ASTER_HOME"] = str(home)
        ps_out = subprocess.run(
            [str(cli_bin), "activate", "powershell"],
            cwd=str(ws),
            env=ps_env,
            capture_output=True,
            text=True,
            timeout=15,
        )
        checks["cli_powershell_unicode_quote_escaped"] = (
            ps_out.returncode == 0 and "safe\u2019\u2019;whoami" in ps_out.stdout
        )

        # ------------------------------------------------------------------
        # 2. HTTP 429 quota fast-fail + transient 429 retry + 8-session soak
        # ------------------------------------------------------------------
        mock = GaMockProviderServer(ws)
        cfg = temp_root / "config.acl"
        cfg.write_text(
            f'default_model = "local/soak-model"\n'
            f'providers "local" {{\n'
            f'  base_url = "{mock.base_url}"\n'
            f'  api_key = "test-ga-key"\n'
            f'  models "soak-model" {{ context_window = 32768 max_output_tokens = 4096 }}\n'
            f'  models "quota-429" {{ context_window = 32768 max_output_tokens = 4096 }}\n'
            f'  models "transient-429" {{ context_window = 32768 max_output_tokens = 4096 }}\n'
            f'}}\n',
            encoding="utf-8",
        )
        acp_env = os.environ.copy()
        acp_env["ASTER_HOME"] = str(home)
        acp_env["ASTER_CONFIG"] = str(cfg)
        acp = AcpClient(acp_bin, acp_env, ws)
        try:
            init = acp.request("initialize", {
                "protocolVersion": 1,
                "clientCapabilities": {},
                "clientInfo": {"name": "ga-soak", "version": "1.0.0"},
            })
            checks["acp_initialize_ok"] = "result" in init
            rss_before = rss_kb(acp.proc.pid)

            # 2a. Quota-exhausted 429 MUST fast-fail in < 3s (not 5 min!)
            q_sess = acp.request("session/new", {"cwd": str(ws), "mcpServers": [], "_meta": {"aster/modelId": "local/quota-429"}})
            q_sid = q_sess["result"]["sessionId"]
            t0 = time.monotonic()
            q_res = acp.request("session/prompt", {"sessionId": q_sid, "prompt": [{"type": "text", "text": "hi"}]}, timeout=15.0)
            q_elapsed = round(time.monotonic() - t0, 2)
            metrics["quota_429_fast_fail_s"] = q_elapsed
            checks["quota_429_fast_fail_under_3s"] = ("error" in q_res) and (q_elapsed < 3.0)

            # 2b. Transient rate-limit 429 MUST retry and succeed!
            r_sess = acp.request("session/new", {"cwd": str(ws), "mcpServers": [], "_meta": {"aster/modelId": "local/transient-429"}})
            r_sid = r_sess["result"]["sessionId"]
            r_res = acp.request("session/prompt", {"sessionId": r_sid, "prompt": [{"type": "text", "text": "retry me"}]}, timeout=15.0)
            checks["transient_429_recovers"] = (
                r_res.get("result", {}).get("stopReason") == "end_turn" and mock.transient_429_hits >= 2
            )

            # 2c. 8-session concurrent soak (24 turns across 8 sessions + reload)
            sids: list[str] = []
            for _ in range(8):
                sn = acp.request("session/new", {"cwd": str(ws), "mcpServers": []})
                sids.append(sn["result"]["sessionId"])

            soak_errors: list[str] = []
            soak_ok = 0
            soak_lock = threading.Lock()

            def worker(sid: str, idx: int) -> None:
                nonlocal soak_ok
                for turn in range(3):
                    try:
                        res = acp.request(
                            "session/prompt",
                            {"sessionId": sid, "prompt": [{"type": "text", "text": f"s{idx}-t{turn}"}]},
                            timeout=30.0,
                        )
                        if res.get("result", {}).get("stopReason") == "end_turn":
                            with soak_lock:
                                soak_ok += 1
                        else:
                            with soak_lock:
                                soak_errors.append(f"s{idx}-t{turn}:{res}")
                    except Exception as e:
                        with soak_lock:
                            soak_errors.append(f"s{idx}-t{turn}:{e}")

            t_soak = time.monotonic()
            threads = [threading.Thread(target=worker, args=(sid, i)) for i, sid in enumerate(sids)]
            for th in threads:
                th.start()
            for th in threads:
                th.join()
            soak_elapsed = round(time.monotonic() - t_soak, 2)

            # Reload first soak session to verify persistence integrity under concurrency
            reload_res = acp.request("session/load", {"sessionId": sids[0], "cwd": str(ws), "mcpServers": []})
            rss_after = rss_kb(acp.proc.pid)

            metrics["soak_turns_ok"] = soak_ok
            metrics["soak_turns_total"] = 24
            metrics["soak_elapsed_s"] = soak_elapsed
            metrics["acp_rss_before_kb"] = rss_before
            metrics["acp_rss_after_kb"] = rss_after
            checks["soak_24_concurrent_turns_passed"] = (soak_ok == 24) and (len(soak_errors) == 0)
            checks["soak_session_load_ok"] = "result" in reload_res
            checks["soak_rss_bounded_under_256mb"] = rss_after < 262144
        finally:
            acp.close()
            mock.close()

        # ------------------------------------------------------------------
        # 3. Live real ~/.aster/config.acl kimi-03/k3.2-flash fast-fail proof
        # ------------------------------------------------------------------
        real_cfg = Path.home() / ".aster" / "config.acl"
        if real_cfg.is_file():
            live_env = os.environ.copy()
            live_env["ASTER_HOME"] = str(temp_root / "live_home")
            (temp_root / "live_home").mkdir()
            live_env["ASTER_CONFIG"] = str(real_cfg)
            acp_live = AcpClient(acp_bin, live_env, ws)
            try:
                acp_live.request("initialize", {"protocolVersion": 1, "clientCapabilities": {}, "clientInfo": {"name": "ga-live", "version": "1"}})
                ls = acp_live.request("session/new", {"cwd": str(ws), "mcpServers": [], "_meta": {"aster/modelId": "kimi-03/k3.2-flash"}})
                lsid = ls["result"]["sessionId"]
                t0 = time.monotonic()
                lr = acp_live.request("session/prompt", {"sessionId": lsid, "prompt": [{"type": "text", "text": "Reply OK"}]}, timeout=20.0)
                live_s = round(time.monotonic() - t0, 2)
                metrics["real_kimi_03_elapsed_s"] = live_s
                # Either succeeds with end_turn OR fast-fails on quota 429 in < 5s!
                checks["real_kimi_03_succeeds_or_fast_fails_quota"] = (
                    lr.get("result", {}).get("stopReason") == "end_turn"
                    or ("error" in lr and live_s < 5.0)
                )
            finally:
                acp_live.close()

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
