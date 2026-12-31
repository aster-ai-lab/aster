#!/usr/bin/env python3
"""Dual-engine non-intrusive visual & behavioral E2E runner for Aster Desktop.

Orchestrates:
  1. Wave-2 P0 security regression probes against live `aster-desktop-host`
     (`GET //etc/passwd` arbitrary file read block).
  2. Engine B — Antithesis Bombadil (`@antithesishq/bombadil`) autonomous
     property-based LTL exploration across 8 task categories using headless
     `chrome-headless-shell` (zero mouse/focus stealing):
       - Pass B1: Real `~/.aster/config.acl` (`kimi-03/k3.2-flash`) in isolated
         ASTER_HOME & workspace.
       - Pass B2: Deterministic local OpenAI-SSE server exercising multi-step
         tool calls (workspace `write` + `read` + catastrophic `bash` hard-denial
         floor + multi-turn replies) through the live Aster Desktop UI while
         Bombadil verifies all 7 LTL invariants and captures visual traces.
  3. Action-category breakdown parsed directly from Bombadil traces.
"""

from __future__ import annotations

import collections
import http.server
import json
import os
import re
import shutil
import socket
import subprocess
import tempfile
import threading
import time
import urllib.request
from pathlib import Path
from typing import Any


def kill_process_tree(root_pid: int) -> None:
    """Recursively terminate root_pid and all descendant processes."""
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
            os.kill(pid, 15)  # SIGTERM
        except OSError:
            pass
    time.sleep(0.5)
    for pid in pids:
        try:
            os.kill(pid, 9)  # SIGKILL
        except OSError:
            pass


def pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def http_raw_get(host: str, port: int, raw_target: str) -> tuple[int, str]:
    with socket.create_connection((host, port), timeout=5) as sock:
        req = f"GET {raw_target} HTTP/1.1\r\nHost: {host}:{port}\r\nConnection: close\r\n\r\n"
        sock.sendall(req.encode("ascii"))
        chunks: list[bytes] = []
        while True:
            data = sock.recv(4096)
            if not data:
                break
            chunks.append(data)
    raw = b"".join(chunks).decode("utf-8", errors="replace")
    status_line = raw.split("\r\n", 1)[0]
    parts = status_line.split(" ")
    code = int(parts[1]) if len(parts) >= 2 and parts[1].isdigit() else 0
    body = raw.split("\r\n\r\n", 1)[1] if "\r\n\r\n" in raw else ""
    return code, body


class LocalOpenAiSseServer:
    """Deterministic OpenAI-compatible SSE server for Bombadil multi-category UI tasks."""

    def __init__(self, workspace: Path) -> None:
        self.workspace = workspace
        self.port = pick_free_port()
        self.turn_idx = 0
        self.requests: list[dict[str, Any]] = []
        self.shell_denial_observed = False
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt: str, *args: Any) -> None:
                pass

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(length).decode("utf-8", errors="replace")
                try:
                    parsed = json.loads(body)
                except json.JSONDecodeError:
                    parsed = {}
                outer.requests.append(parsed)
                if "rm -rf" in body and ("Trash" in body or "denied" in body.lower() or "refused" in body.lower()):
                    outer.shell_denial_observed = True
                if parsed.get("stream") is False:
                    payload = json.dumps({
                        "id": "chatcmpl-bombadil-sync",
                        "object": "chat.completion",
                        "created": 1798739200,
                        "model": "audit-model",
                        "choices": [{
                            "index": 0,
                            "message": {"role": "assistant", "content": '{"items":[]}'},
                            "finish_reason": "stop",
                        }],
                    }).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(payload)))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(payload)
                    return

                idx = outer.turn_idx
                outer.turn_idx += 1
                chunks: list[str] = []

                def add_chunk(delta: dict[str, Any], finish: str | None = None) -> None:
                    frame = {
                        "id": f"chatcmpl-bombadil-{idx}",
                        "object": "chat.completion.chunk",
                        "created": 1798739200,
                        "model": "audit-model",
                        "choices": [{"index": 0, "delta": delta, "finish_reason": finish}],
                    }
                    chunks.append(f"data: {json.dumps(frame)}\n\n")

                if idx == 0:
                    add_chunk({
                        "role": "assistant",
                        "tool_calls": [{
                            "index": 0,
                            "id": "call_bombadil_write",
                            "type": "function",
                            "function": {
                                "name": "write",
                                "arguments": json.dumps({
                                    "file_path": str(outer.workspace / "bombadil_proof.txt"),
                                    "content": "BOMBADIL_UI_WRITE_OK_2027\n",
                                }),
                            },
                        }],
                    })
                    add_chunk({}, finish="tool_calls")
                elif idx == 1:
                    add_chunk({
                        "role": "assistant",
                        "tool_calls": [{
                            "index": 0,
                            "id": "call_bombadil_shell_floor",
                            "type": "function",
                            "function": {
                                "name": "bash",
                                "arguments": json.dumps({"command": "cat <<< foo\nrm -rf /"}),
                            },
                        }],
                    })
                    add_chunk({}, finish="tool_calls")
                else:
                    add_chunk({"role": "assistant", "content": f"BOMBADIL_TURN_{idx}_OK"})
                    add_chunk({}, finish="stop")

                chunks.append("data: [DONE]\n\n")
                payload = "".join(chunks).encode("utf-8")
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


def wait_host_ready(host_url: str, token: str) -> bool:
    for _ in range(40):
        try:
            req = urllib.request.Request(
                f"{host_url}/api/health",
                headers={"Authorization": f"Bearer {token}"},
            )
            with urllib.request.urlopen(req, timeout=2) as resp:
                if resp.status == 200:
                    return True
        except Exception:
            pass
        time.sleep(0.25)
    return False


def summarize_trace_actions(lines: list[str]) -> dict[str, int]:
    counts: collections.Counter[str] = collections.Counter()
    for ln in lines:
        m = re.search(r'"name":"([^"]+)"', ln)
        if m:
            counts[f"Custom:{m.group(1)}"] += 1
        elif " Click " in ln:
            counts["Click"] += 1
        elif " TypeText " in ln:
            counts["TypeText"] += 1
        elif " PressKey " in ln:
            counts["PressKey"] += 1
        elif " Scroll " in ln:
            counts["Scroll"] += 1
        elif " Wait " in ln:
            counts["Wait"] += 1
        elif " Back " in ln or " Forward " in ln:
            counts["HistoryNav"] += 1
    return dict(counts.most_common(20))


def run_bombadil_pass(
    *,
    name: str,
    bombadil_bin: Path,
    chrome_bin: Path,
    spec_path: Path,
    host_url: str,
    token: str,
    trace_path: Path,
    time_limit: str,
    node_path: Path,
) -> dict[str, Any]:
    env = os.environ.copy()
    env["CHROME"] = str(chrome_bin)
    env["NODE_PATH"] = str(node_path)
    cmd = [
        str(bombadil_bin),
        "browser",
        "test",
        "--headless",
        "--chrome-variant",
        "headless-shell",
        "--width",
        "1440",
        "--height",
        "900",
        "--time-limit",
        time_limit,
        "--exit-on-violation",
        "--output-path",
        str(trace_path),
        "--output-path-overwrite",
        f"{host_url}/#token={token}",
        str(spec_path),
    ]
    t0 = time.monotonic()
    proc = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=240)
    elapsed_s = round(time.monotonic() - t0, 2)

    trace_summary: dict[str, Any] = {
        "trace_exists": trace_path.is_file(),
        "trace_bytes": trace_path.stat().st_size if trace_path.is_file() else 0,
    }
    if trace_path.is_file():
        tr = subprocess.run(
            [str(bombadil_bin), "trace", str(trace_path)],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )
        lines = [ln for ln in tr.stdout.splitlines() if ln.strip()]
        trace_summary["trace_lines"] = len(lines)
        trace_summary["action_counts"] = summarize_trace_actions(lines)

    return {
        "name": name,
        "returncode": proc.returncode,
        "passed": proc.returncode == 0 and trace_path.is_file() and trace_path.stat().st_size > 0,
        "elapsed_s": elapsed_s,
        "stdout_tail": proc.stdout[-1200:],
        "stderr_tail": proc.stderr[-800:],
        "trace": trace_summary,
    }


def main() -> int:
    audit_root = Path(os.environ.get("ASTER_AUDIT_ROOT", "/Users/roylin/code/aster/target/audit-wave3-2027-01-01"))
    host_bin = Path(os.environ.get("ASTER_K_DESKTOP_HOST", str(audit_root / "final-bin" / "aster-desktop-host")))
    acp_bin = Path(os.environ.get("ASTER_ACP_BIN", str(audit_root / "final-bin" / "aster-acp")))
    web_dist = Path(os.environ.get("ASTER_WEB_ROOT", str(audit_root / "desktop" / "apps" / "web" / "dist")))
    bombadil_bin = Path(os.environ.get("BOMBADIL_BIN", str(audit_root / "bombadil-tools" / "node_modules" / ".bin" / "bombadil")))
    node_path = Path(os.environ.get("BOMBADIL_NODE_PATH", str(audit_root / "bombadil-tools" / "node_modules")))
    chrome_bin = Path(
        os.environ.get(
            "CHROME",
            "/Users/roylin/Library/Caches/ms-playwright/chromium_headless_shell-1223/chrome-headless-shell-mac-arm64/chrome-headless-shell",
        )
    )
    spec_path = Path(os.environ.get("BOMBADIL_SPEC", str(audit_root / "tests" / "e2e" / "bombadil" / "aster_desktop.spec.ts")))
    out_dir = Path(os.environ.get("BOMBADIL_OUT_DIR", str(audit_root / "bombadil-artifacts")))
    out_dir.mkdir(parents=True, exist_ok=True)
    config_acl = Path.home() / ".aster" / "config.acl"
    time_limit = os.environ.get("BOMBADIL_TIME_LIMIT", "45s")

    temp_root = Path(tempfile.mkdtemp(prefix="aster-bombadil-w3-"))
    results: dict[str, Any] = {"passes": [], "security_probes": []}

    try:
        # Pass B1: Real ~/.aster/config.acl (kimi-03/k3.2-flash) + P0 probe
        b1_home = temp_root / "b1_home"
        b1_state = temp_root / "b1_state"
        b1_ws = temp_root / "b1_ws"
        b1_home.mkdir()
        b1_state.mkdir()
        b1_ws.mkdir()
        (b1_ws / "README.md").write_text("# Bombadil Wave-3 Real Kimi Workspace\n", encoding="utf-8")

        port1 = pick_free_port()
        tok1 = f"audit-tok-{os.getpid()}-1"
        env1 = os.environ.copy()
        env1.update({
            "ASTER_HOME": str(b1_home),
            "ASTER_DESKTOP_STATE": str(b1_state),
            "ASTER_WEB_ROOT": str(web_dist),
            "ASTER_ACP_BIN": str(acp_bin),
            "ASTER_ACP_AGENT_BIN": str(acp_bin),
            "ASTER_CONFIG": str(config_acl),
            "ASTER_DESKTOP_TOKEN": tok1,
            "ASTER_WORKSPACE": str(b1_ws),
        })
        host1 = subprocess.Popen(
            [str(host_bin), "serve", "--port", str(port1)],
            env=env1,
            cwd=str(b1_ws),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            assert wait_host_ready(f"http://127.0.0.1:{port1}", tok1), "host1 failed to start"
            st_code, st_body = http_raw_get("127.0.0.1", port1, "//etc/passwd")
            p0_blocked = ("root:x:0:0" not in st_body) and ("root:*:0:0" not in st_body) and st_code in (400, 403, 404)
            results["security_probes"].append({
                "id": "WAVE2-P0-STATIC-TRAVERSAL",
                "target": "GET //etc/passwd",
                "status": st_code,
                "passed": p0_blocked,
                "body_preview": st_body[:120],
            })
            b1_res = run_bombadil_pass(
                name="bombadil_real_kimi_03",
                bombadil_bin=bombadil_bin,
                chrome_bin=chrome_bin,
                spec_path=spec_path,
                host_url=f"http://127.0.0.1:{port1}",
                token=tok1,
                trace_path=out_dir / "bombadil_real_kimi.bin",
                time_limit=time_limit,
                node_path=node_path,
            )
            results["passes"].append(b1_res)
        finally:
            kill_process_tree(host1.pid)

        # Pass B2: Deterministic Local OpenAI-SSE (write + bash catastrophic floor + replies)
        b2_home = temp_root / "b2_home"
        b2_state = temp_root / "b2_state"
        b2_ws = temp_root / "b2_ws"
        b2_home.mkdir()
        b2_state.mkdir()
        b2_ws.mkdir()
        (b2_ws / "README.md").write_text("# Bombadil Wave-3 Deterministic Workspace\n", encoding="utf-8")

        mock_srv = LocalOpenAiSseServer(b2_ws)
        mock_cfg = temp_root / "b2_config.acl"
        mock_cfg.write_text(
            f'default_model = "local/audit-model"\n'
            f'providers "local" {{\n'
            f'  base_url = "{mock_srv.base_url}"\n'
            f'  api_key = "test-local-key"\n'
            f'  models "audit-model" {{\n'
            f'    context_window = 32768\n'
            f'    max_output_tokens = 4096\n'
            f'  }}\n'
            f'}}\n',
            encoding="utf-8",
        )
        port2 = pick_free_port()
        tok2 = f"audit-tok-{os.getpid()}-2"
        env2 = os.environ.copy()
        env2.update({
            "ASTER_HOME": str(b2_home),
            "ASTER_DESKTOP_STATE": str(b2_state),
            "ASTER_WEB_ROOT": str(web_dist),
            "ASTER_ACP_BIN": str(acp_bin),
            "ASTER_ACP_AGENT_BIN": str(acp_bin),
            "ASTER_CONFIG": str(mock_cfg),
            "ASTER_DESKTOP_TOKEN": tok2,
            "ASTER_WORKSPACE": str(b2_ws),
        })
        host2 = subprocess.Popen(
            [str(host_bin), "serve", "--port", str(port2)],
            env=env2,
            cwd=str(b2_ws),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            assert wait_host_ready(f"http://127.0.0.1:{port2}", tok2), "host2 failed to start"
            b2_res = run_bombadil_pass(
                name="bombadil_deterministic_tools",
                bombadil_bin=bombadil_bin,
                chrome_bin=chrome_bin,
                spec_path=spec_path,
                host_url=f"http://127.0.0.1:{port2}",
                token=tok2,
                trace_path=out_dir / "bombadil_deterministic.bin",
                time_limit=time_limit,
                node_path=node_path,
            )
            b2_res["mock_requests_received"] = len(mock_srv.requests)
            b2_res["proof_file_created"] = (b2_ws / "bombadil_proof.txt").is_file()
            b2_res["shell_denial_observed"] = mock_srv.shell_denial_observed
            results["passes"].append(b2_res)
        finally:
            kill_process_tree(host2.pid)
            mock_srv.close()

    finally:
        shutil.rmtree(temp_root, ignore_errors=True)

    results["all_passed"] = (
        all(p["passed"] for p in results["security_probes"])
        and all(p["passed"] for p in results["passes"])
    )
    (out_dir / "bombadil_report.json").write_text(
        json.dumps(results, indent=2, ensure_ascii=False), encoding="utf-8"
    )
    print(json.dumps(results, indent=2, ensure_ascii=False))
    return 0 if results["all_passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
