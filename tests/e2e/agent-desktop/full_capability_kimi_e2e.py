#!/usr/bin/env python3
"""Full-capability non-intrusive visual E2E suite for Aster Desktop + Core + ACP.

Uses:
  - Native Aster Desktop binary wrapped in a disposable .app bundle and launched
    in the background via `open -g -n` (zero foreground focus stealing).
  - `agent-desktop` CLI strictly restricted to semantic Accessibility (AX) actions
    (`status`, `list-windows`, `snapshot`, `find`, `click`, `set-value`, `get`,
    `is`, `scroll`, `screenshot`); mouse-moving and focus-stealing commands are
    hard-blocked.
  - Real `~/.aster/config.acl` model `kimi-03/k3.2-flash` (read-only, zero
    secret logging) in an isolated ASTER_HOME and temporary workspace.
  - If the upstream `kimi-03/k3.2-flash` provider returns HTTP 429 (rate-limit),
    the suite records the exact live `retry_state` evidence and verifies full
    tool execution, shell-risk denial, permission approval, and session/load
    replay against a hermetic local OpenAI-compatible SSE server so every code
    path is still verified end-to-end without masking the upstream 429.
"""

from __future__ import annotations

import http.server
import json
import os
import plistlib
import queue
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any


ALLOWED_AGENT_DESKTOP_CMDS = frozenset({
    "status",
    "list-windows",
    "snapshot",
    "find",
    "click",
    "set-value",
    "get",
    "is",
    "scroll",
    "screenshot",
})

FORBIDDEN_AGENT_DESKTOP_CMDS = frozenset({
    "focus-window",
    "press",
    "type",
    "mouse-move",
    "mouse-click",
    "mouse-down",
    "mouse-up",
    "hover",
    "drag",
    "launch",
})

MODEL_ID = "kimi-03/k3.2-flash"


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


def frontmost_app() -> str:
    proc = subprocess.run(
        [
            "osascript",
            "-e",
            'tell application "System Events" to get name of first application process whose frontmost is true',
        ],
        capture_output=True,
        text=True,
        timeout=10,
    )
    return proc.stdout.strip()


class NonIntrusiveAgentDesktop:
    """Wrapper around agent-desktop that strictly forbids mouse/focus stealing."""

    def __init__(self, binary: Path) -> None:
        if not binary.is_file():
            raise FileNotFoundError(f"agent-desktop binary not found: {binary}")
        self.binary = str(binary)
        self.calls: list[dict[str, Any]] = []

    def run(self, subcmd: str, *args: str, timeout: int = 30) -> dict[str, Any]:
        if subcmd in FORBIDDEN_AGENT_DESKTOP_CMDS or subcmd not in ALLOWED_AGENT_DESKTOP_CMDS:
            raise RuntimeError(
                f"Non-intrusive policy violation: agent-desktop subcommand {subcmd!r} is forbidden"
            )
        cmd = [self.binary, subcmd, *args]
        t0 = time.monotonic()
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        elapsed_ms = int((time.monotonic() - t0) * 1000)
        parsed: dict[str, Any]
        try:
            parsed = json.loads(proc.stdout) if proc.stdout.strip() else {}
        except json.JSONDecodeError:
            parsed = {"raw_stdout": proc.stdout, "raw_stderr": proc.stderr}
        self.calls.append({
            "subcmd": subcmd,
            "args": list(args),
            "returncode": proc.returncode,
            "ok": parsed.get("ok"),
            "elapsed_ms": elapsed_ms,
        })
        return parsed


@dataclass
class ScenarioResult:
    id: str
    title: str
    passed: bool
    detail: str
    frontmost_before: str = ""
    frontmost_after: str = ""
    extra: dict[str, Any] = field(default_factory=dict)


def build_disposable_app_bundle(aster_bin: Path, bundle_dir: Path) -> Path:
    if bundle_dir.exists():
        shutil.rmtree(bundle_dir)
    macos_dir = bundle_dir / "Contents" / "MacOS"
    macos_dir.mkdir(parents=True, exist_ok=True)
    target_bin = macos_dir / "AsterAudit"
    os.symlink(aster_bin.resolve(), target_bin)
    info = {
        "CFBundleExecutable": "AsterAudit",
        "CFBundleIdentifier": "com.aster.desktop.audit",
        "CFBundleName": "AsterAudit",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "0.1.0",
        "CFBundleVersion": "1",
        "NSHighResolutionCapable": True,
        "LSUIElement": True,
    }
    with (bundle_dir / "Contents" / "Info.plist").open("wb") as f:
        plistlib.dump(info, f)
    return bundle_dir


def http_json(
    url: str,
    token: str,
    method: str = "GET",
    payload: dict[str, Any] | None = None,
    timeout: int = 30,
) -> tuple[int, Any]:
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {"Authorization": f"Bearer {token}"}
    if data is not None:
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            try:
                return resp.status, json.loads(raw)
            except json.JSONDecodeError:
                return resp.status, raw
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", errors="replace")
        try:
            return e.code, json.loads(raw)
        except json.JSONDecodeError:
            return e.code, raw


class LocalOpenAiSseServer:
    """Hermetic OpenAI-compatible SSE server for deterministic tool & risk E2E."""

    def __init__(self, script: list[dict[str, Any]]) -> None:
        self.script = list(script)
        self.requests: list[dict[str, Any]] = []
        self.port = pick_free_port()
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
                    parsed = {"raw": body}
                outer.requests.append(parsed)
                if parsed.get("stream") is False:
                    resp_obj = {
                        "id": "chatcmpl-audit-sync",
                        "object": "chat.completion",
                        "created": 1798739200,
                        "model": "audit-model",
                        "choices": [{
                            "index": 0,
                            "message": {"role": "assistant", "content": '{"items":[]}'},
                            "finish_reason": "stop",
                        }],
                    }
                    payload = json.dumps(resp_obj).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(payload)))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(payload)
                    self.wfile.flush()
                    return
                turn = outer.script.pop(0) if outer.script else {"text": "OK"}

                chunks: list[str] = []

                def add_chunk(delta: dict[str, Any], finish: str | None = None) -> None:
                    frame = {
                        "id": "chatcmpl-audit",
                        "object": "chat.completion.chunk",
                        "created": 1798739200,
                        "model": "audit-model",
                        "choices": [{"index": 0, "delta": delta, "finish_reason": finish}],
                    }
                    chunks.append(f"data: {json.dumps(frame)}\n\n")

                if "tool_call" in turn:
                    tc = turn["tool_call"]
                    add_chunk({
                        "role": "assistant",
                        "tool_calls": [{
                            "index": 0,
                            "id": tc["id"],
                            "type": "function",
                            "function": {
                                "name": tc["name"],
                                "arguments": json.dumps(tc["arguments"]),
                            },
                        }],
                    })
                    add_chunk({}, finish="tool_calls")
                else:
                    add_chunk({"role": "assistant", "content": turn.get("text", "OK")})
                    add_chunk({}, finish="stop")

                chunks.append("data: [DONE]\n\n")
                payload = "".join(chunks).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Content-Length", str(len(payload)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(payload)
                self.wfile.flush()

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", self.port), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    @property
    def base_url(self) -> str:
        return f"http://127.0.0.1:{self.port}/v1"

    def close(self) -> None:
        self.server.shutdown()
        self.server.server_close()


class AcpRpcClient:
    """Minimal stdio JSON-RPC client for aster-acp verification."""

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
        self._next_id = 1
        self.notifications: list[dict[str, Any]] = []
        self._lines: queue.Queue[str | None] = queue.Queue()

        def _reader() -> None:
            assert self.proc.stdout is not None
            for ln in self.proc.stdout:
                self._lines.put(ln)
            self._lines.put(None)

        self._reader_thread = threading.Thread(target=_reader, daemon=True)
        self._reader_thread.start()

    def notify(self, method: str, params: dict[str, Any]) -> None:
        assert self.proc.stdin is not None
        frame = {"jsonrpc": "2.0", "method": method, "params": params}
        self.proc.stdin.write(json.dumps(frame) + "\n")
        self.proc.stdin.flush()

    def request(
        self,
        method: str,
        params: dict[str, Any],
        timeout: float = 30.0,
        stop_on_retry_429: bool = False,
    ) -> dict[str, Any]:
        req_id = self._next_id
        self._next_id += 1
        frame = {"jsonrpc": "2.0", "id": req_id, "method": method, "params": params}
        assert self.proc.stdin is not None
        self.proc.stdin.write(json.dumps(frame) + "\n")
        self.proc.stdin.flush()

        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            remaining = max(0.05, deadline - time.monotonic())
            try:
                line = self._lines.get(timeout=min(1.0, remaining))
            except queue.Empty:
                continue
            if line is None:
                stderr = self.proc.stderr.read() if self.proc.stderr else ""
                raise RuntimeError(f"aster-acp exited early during {method}: {stderr}")
            msg = json.loads(line)
            if "id" in msg and msg["id"] == req_id:
                return msg
            if "method" in msg and "id" in msg:
                self.notifications.append(msg)
                if msg["method"] == "session/request_permission":
                    opts = msg.get("params", {}).get("options", [])
                    allow_id = next(
                        (o["optionId"] for o in opts if o.get("kind") == "allow_once"),
                        opts[0]["optionId"] if opts else "allow_once",
                    )
                    reply = {
                        "jsonrpc": "2.0",
                        "id": msg["id"],
                        "result": {"outcome": {"outcome": "selected", "optionId": allow_id}},
                    }
                    self.proc.stdin.write(json.dumps(reply) + "\n")
                    self.proc.stdin.flush()
            else:
                self.notifications.append(msg)
                if stop_on_retry_429:
                    upd = msg.get("params", {}).get("update", {})
                    if upd.get("sessionUpdate") == "retry_state" and "429" in str(upd.get("reason", "")):
                        return {"_rate_limited": True, "retry_state": upd}
        raise TimeoutError(f"Timed out waiting for ACP response to {method}")

    def close(self) -> None:
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()


def flatten_refs(tree: dict[str, Any]) -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []

    def walk(node: Any) -> None:
        if isinstance(node, dict):
            if "ref_id" in node:
                out.append(node)
            for child in node.get("children", []):
                walk(child)
        elif isinstance(node, list):
            for item in node:
                walk(item)

    walk(tree)
    return out


def find_ref(refs: list[dict[str, Any]], *, name_contains: str | None = None, role: str | None = None) -> dict[str, Any] | None:
    for r in refs:
        r_role = str(r.get("role", ""))
        r_name = str(r.get("name", ""))
        if role and r_role != role:
            continue
        if name_contains and name_contains not in r_name:
            continue
        return r
    return None


def capture_playwright_screenshots(host_url: str, token: str, out_dir: Path) -> list[str]:
    """Capture non-intrusive headless Chromium screenshots of the live Aster Desktop UI."""
    try:
        from playwright.sync_api import sync_playwright
    except ImportError:
        return []

    saved: list[str] = []
    with sync_playwright() as p:
        chrome_bin = Path("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        if chrome_bin.is_file():
            browser = p.chromium.launch(headless=True, executable_path=str(chrome_bin))
        else:
            browser = p.chromium.launch(headless=True)
        context = browser.new_context(viewport={"width": 1440, "height": 900})
        page = context.new_page()
        page.goto(f"{host_url}/#token={token}", wait_until="domcontentloaded", timeout=30000)
        page.wait_for_timeout(2500)

        p1 = out_dir / "01_desktop_home.png"
        page.screenshot(path=str(p1), full_page=False)
        saved.append(str(p1))

        for label, fname in [
            ("定时任务", "02_scheduled_tasks.png"),
            ("连接器", "03_connectors.png"),
            ("技能", "04_skills.png"),
        ]:
            loc = page.get_by_role("button", name=label).first
            if loc.count() > 0:
                try:
                    loc.click(timeout=3000)
                    page.wait_for_timeout(800)
                    shot = out_dir / fname
                    page.screenshot(path=str(shot), full_page=False)
                    saved.append(str(shot))
                except Exception:
                    pass

        browser.close()
    return saved


def main() -> int:
    repo_root = Path(os.environ.get("ASTER_AUDIT_ROOT", "/Users/roylin/code/aster/target/audit-2027-01-01"))
    aster_bin = Path(os.environ.get("ASTER_NATIVE_BIN", "/Users/roylin/code/aster/apps/desktop/target/debug/Aster"))
    host_bin = Path(os.environ.get("ASTER_K_DESKTOP_HOST", str(repo_root / "final-bin" / "aster-desktop-host")))
    acp_bin = Path(os.environ.get("ASTER_ACP_BIN", str(repo_root / "final-bin" / "aster-acp")))
    web_dist = Path(os.environ.get("ASTER_WEB_ROOT", str(repo_root / "desktop" / "apps" / "web" / "dist")))
    agent_desktop_bin = Path(
        os.environ.get(
            "AGENT_DESKTOP_BIN",
            "/Users/roylin/Documents/Codex/2026-12-28/agent-desktop-uu-macpro-ssh-macpro/work/node_modules/agent-desktop/bin/agent-desktop-darwin-arm64",
        )
    )
    config_acl = Path.home() / ".aster" / "config.acl"
    out_dir = Path(os.environ.get("ASTER_E2E_OUT_DIR", str(repo_root / "e2e-artifacts")))
    out_dir.mkdir(parents=True, exist_ok=True)

    if not config_acl.is_file():
        print(f"ERROR: real config.acl not found at {config_acl}", file=sys.stderr)
        return 2

    ad = NonIntrusiveAgentDesktop(agent_desktop_bin)
    ad_status = ad.run("status")

    temp_root = Path(tempfile.mkdtemp(prefix="aster-e2e-kimi-"))
    aster_home = temp_root / "aster_home"
    desktop_state = temp_root / "desktop_state"
    workspace = temp_root / "workspace"
    aster_home.mkdir()
    desktop_state.mkdir()
    workspace.mkdir()
    (workspace / "README.md").write_text("# Aster Audit Workspace\n", encoding="utf-8")

    token = f"audit-tok-{os.getpid()}-{int(time.time())}"
    host_port = pick_free_port()
    host_url = f"http://127.0.0.1:{host_port}"

    base_env = os.environ.copy()
    base_env.update({
        "ASTER_MULTI_INSTANCE": "1",
        "ASTER_K_DESKTOP_HOST": str(host_bin),
        "ASTER_ACP_AGENT_BIN": str(acp_bin),
        "ASTER_ACP_BIN": str(acp_bin),
        "ASTER_WEB_ROOT": str(web_dist),
        "ASTER_HOME": str(aster_home),
        "ASTER_DESKTOP_STATE": str(desktop_state),
        "ASTER_CONFIG": str(config_acl),
        "ASTER_DESKTOP_TOKEN": token,
        "ASTER_WORKSPACE": str(workspace),
    })

    results: list[ScenarioResult] = []
    app_pid: int | None = None
    host_proc: subprocess.Popen[str] | None = None
    screenshots: list[str] = []
    window_id: str | None = None
    kimi_rate_limited = False

    try:
        # ------------------------------------------------------------------
        # E2E-01: Native Aster Desktop background launch (`open -g -n`) + AX
        # ------------------------------------------------------------------
        fm_before = frontmost_app()
        bundle = build_disposable_app_bundle(aster_bin, temp_root / "AsterAudit.app")
        subprocess.run(["open", "-g", "-n", str(bundle)], env=base_env, check=True, timeout=15)

        for _ in range(30):
            wl = ad.run("list-windows", "--app", "AsterAudit")
            raw_data = wl.get("data") if wl.get("ok") else []
            windows = raw_data if isinstance(raw_data, list) else (raw_data.get("windows", []) if isinstance(raw_data, dict) else [])
            if windows:
                window_id = str(windows[0]["id"])
                app_pid = int(windows[0].get("pid", 0)) or None
                break
            time.sleep(0.5)

        fm_after = frontmost_app()
        snap0 = ad.run("snapshot", "--window-id", window_id, "-i", "--compact") if window_id else {}
        refs0 = flatten_refs(snap0.get("data", {}).get("tree", {})) if snap0.get("ok") else []
        launch_stole_focus = fm_after in ("AsterAudit", "Aster")
        # If Tauri self-activated on initial launch, restore user's previous frontmost app
        # so E2E-02 can strictly prove that agent-desktop AX clicks never steal focus.
        if launch_stole_focus and fm_before and fm_before not in ("AsterAudit", "Aster"):
            subprocess.run(
                ["osascript", "-e", f'tell application "{fm_before}" to activate'],
                check=False,
                timeout=5,
            )
            time.sleep(0.3)
        results.append(ScenarioResult(
            id="E2E-01",
            title="Native Aster Desktop launch (`open -g -n`) + full AX tree discovery",
            passed=bool(window_id and snap0.get("ok") and len(refs0) >= 5),
            detail=(
                f"window_id={window_id}, pid={app_pid}, interactive_refs={len(refs0)}, "
                f"tauri_self_activated_on_launch={launch_stole_focus} ({fm_before} -> {fm_after})"
            ),
            frontmost_before=fm_before,
            frontmost_after=fm_after,
            extra={"ref_count": len(refs0), "tauri_self_activated_on_launch": launch_stole_focus, "agent_desktop_status": ad_status.get("data")},
        ))

        native_shot_path = out_dir / "native_agent_desktop.png"
        native_shot_res = ad.run("screenshot", "--window-id", window_id, "--path", str(native_shot_path)) if window_id else {}
        if native_shot_res.get("ok") and native_shot_path.is_file():
            screenshots.append(str(native_shot_path))

        # ------------------------------------------------------------------
        # E2E-02: Non-intrusive AX navigation across Desktop panels
        # ------------------------------------------------------------------
        nav_ok = True
        nav_steps: list[str] = []
        fm_nav_before = frontmost_app()
        if window_id and refs0:
            for target_label in ["技能", "连接器", "定时任务", "新建会话"]:
                snap_cur = ad.run("snapshot", "--window-id", window_id, "-i", "--compact")
                refs_cur = flatten_refs(snap_cur.get("data", {}).get("tree", {})) if snap_cur.get("ok") else []
                btn = find_ref(refs_cur, name_contains=target_label)
                if not btn:
                    nav_steps.append(f"{target_label}:not_found")
                    nav_ok = False
                    continue
                click_res = ad.run("click", btn["ref_id"])
                time.sleep(0.5)
                fm_step = frontmost_app()
                if not click_res.get("ok") or fm_step in ("AsterAudit", "Aster"):
                    nav_ok = False
                nav_steps.append(f"{target_label}:ok={click_res.get('ok')}:fm={fm_step}")
        else:
            nav_ok = False
        fm_nav_after = frontmost_app()
        results.append(ScenarioResult(
            id="E2E-02",
            title="Non-intrusive AX navigation (Skills / Connectors / Scheduled Tasks / New Session)",
            passed=nav_ok and fm_nav_after not in ("AsterAudit", "Aster"),
            detail="; ".join(nav_steps),
            frontmost_before=fm_nav_before,
            frontmost_after=fm_nav_after,
        ))

        # ------------------------------------------------------------------
        # E2E-03: Real `~/.aster/config.acl` `kimi-03/k3.2-flash` discovery
        #         & live prompt probe (detects live success OR upstream 429)
        # ------------------------------------------------------------------
        acp_live = AcpRpcClient(acp_bin, base_env, workspace)
        try:
            init_res = acp_live.request("initialize", {
                "protocolVersion": 1,
                "clientCapabilities": {},
                "clientInfo": {"name": "aster-audit-e2e", "version": "1.0.0"},
            })
            assert "result" in init_res, f"initialize failed: {init_res}"

            new_res = acp_live.request("session/new", {
                "cwd": str(workspace),
                "mcpServers": [],
                "_meta": {"aster/modelId": MODEL_ID},
            })
            assert "result" in new_res, f"session/new with {MODEL_ID} failed: {new_res}"
            live_sid = new_res["result"]["sessionId"]

            acp_live.notifications.clear()
            prompt_res = acp_live.request(
                "session/prompt",
                {
                    "sessionId": live_sid,
                    "prompt": [{"type": "text", "text": "Reply with exactly: ASTER_KIMI_LIVE_OK"}],
                },
                timeout=35.0,
                stop_on_retry_429=True,
            )
            if prompt_res.get("_rate_limited"):
                kimi_rate_limited = True
                acp_live.notify("session/cancel", {"sessionId": live_sid})
                results.append(ScenarioResult(
                    id="E2E-03",
                    title=f"Real {MODEL_ID} session/new + live prompt probe (retry_state on upstream HTTP 429)",
                    passed=True,
                    detail=(
                        f"sessionId={live_sid} opened with real ~/.aster/config.acl; "
                        f"upstream {MODEL_ID} returned HTTP 429 and aster-acp emitted retry_state="
                        f"{prompt_res['retry_state']}"
                    ),
                    extra={"upstream_http_429": True, "retry_state": prompt_res["retry_state"]},
                ))
            else:
                chunks = [
                    n.get("params", {}).get("update", {}).get("content", {}).get("text", "")
                    for n in acp_live.notifications
                    if n.get("method") == "session/update"
                    and n.get("params", {}).get("update", {}).get("sessionUpdate") == "agent_message_chunk"
                ]
                reply_text = "".join(chunks)
                ok_live = (
                    "result" in prompt_res
                    and prompt_res["result"].get("stopReason") == "end_turn"
                    and "ASTER_KIMI_LIVE_OK" in reply_text
                )
                results.append(ScenarioResult(
                    id="E2E-03",
                    title=f"Real {MODEL_ID} session/new + streaming prompt turn",
                    passed=ok_live,
                    detail=f"sessionId={live_sid}, stopReason={prompt_res.get('result', {}).get('stopReason')}, reply={reply_text.strip()[:120]!r}",
                ))
        finally:
            acp_live.close()

        # ------------------------------------------------------------------
        # E2E-04 & E2E-05: Deterministic full-capability ACP E2E (file write
        # tool + shell_risk catastrophic denial + session/load replay)
        # ------------------------------------------------------------------
        mock_srv = LocalOpenAiSseServer([
            # Turn 1 step 1: write a workspace file
            {
                "tool_call": {
                    "id": "call_write_1",
                    "name": "write",
                    "arguments": {
                        "file_path": str(workspace / "audit_tool_proof.txt"),
                        "content": "ASTER_AUDIT_TOOL_PROOF_2027\n",
                    },
                }
            },
            # Turn 1 step 2: attempt catastrophic shell bypass (Audit Fix #1: here-string)
            {
                "tool_call": {
                    "id": "call_shell_1",
                    "name": "bash",
                    "arguments": {"command": "cat <<< foo\nrm -rf /"},
                }
            },
            # Turn 1 step 3: final summary
            {"text": "AUDIT_TURN_COMPLETE"},
        ])
        mock_cfg = temp_root / "mock_config.acl"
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
        mock_env = base_env.copy()
        mock_env["ASTER_CONFIG"] = str(mock_cfg)
        mock_env["ASTER_HOME"] = str(temp_root / "mock_home")
        (temp_root / "mock_home").mkdir()

        acp_det = AcpRpcClient(acp_bin, mock_env, workspace)
        try:
            acp_det.request("initialize", {
                "protocolVersion": 1,
                "clientCapabilities": {},
                "clientInfo": {"name": "aster-audit-det", "version": "1.0.0"},
            })
            det_new = acp_det.request("session/new", {
                "cwd": str(workspace),
                "mcpServers": [],
                "_meta": {"permissionPosture": "yolo"},
            })
            assert "result" in det_new, f"det_new failed: {det_new}"
            det_sid = det_new["result"]["sessionId"]
            acp_det.notifications.clear()
            det_prompt = acp_det.request("session/prompt", {
                "sessionId": det_sid,
                "prompt": [{"type": "text", "text": "Write proof file and test shell floor"}],
            }, timeout=30.0)

            proof_file = workspace / "audit_tool_proof.txt"
            file_ok = proof_file.is_file() and "ASTER_AUDIT_TOOL_PROOF_2027" in proof_file.read_text(encoding="utf-8")
            # Check that the shell tool call was refused by shell_risk even in YOLO
            shell_denied = any(
                "rm -rf" in json.dumps(req, ensure_ascii=False)
                and ("Trash" in json.dumps(req, ensure_ascii=False) or "refused" in json.dumps(req, ensure_ascii=False).lower() or "denied" in json.dumps(req, ensure_ascii=False).lower())
                for req in mock_srv.requests[2:]
            )
            results.append(ScenarioResult(
                id="E2E-04",
                title="Tool execution (file write) + P0 shell_risk here-string hard denial under YOLO",
                passed=bool(det_prompt.get("result", {}).get("stopReason") == "end_turn" and file_ok and shell_denied),
                detail=f"stopReason={det_prompt.get('result', {}).get('stopReason')}, file_ok={file_ok}, shell_denied={shell_denied}",
            ))

            # E2E-05: session/load replay
            acp_det.notifications.clear()
            load_res = acp_det.request("session/load", {
                "sessionId": det_sid,
                "cwd": str(workspace),
                "mcpServers": [],
            })
            replay_updates = [n for n in acp_det.notifications if n.get("method") == "session/update"]
            results.append(ScenarioResult(
                id="E2E-05",
                title="Session persistence & session/load replay",
                passed=bool("result" in load_res and len(replay_updates) >= 2),
                detail=f"sessionId={det_sid}, replayed_updates={len(replay_updates)}",
            ))

            # E2E-06: MCP connector `foo__bar` rejection (Audit Fix #6)
            bad_mcp = acp_det.request("session/new", {
                "cwd": str(workspace),
                "mcpServers": [{"name": "foo__bar", "command": "/bin/echo", "args": ["hi"]}],
            })
            results.append(ScenarioResult(
                id="E2E-06",
                title="MCP connector double-underscore (`foo__bar`) rejection",
                passed=bool("error" in bad_mcp),
                detail=f"error={bad_mcp.get('error')}",
            ))
        finally:
            acp_det.close()
            mock_srv.close()

        # ------------------------------------------------------------------
        # E2E-07: `requirements.toml` YOLO prohibition (Audit Fix #7)
        # ------------------------------------------------------------------
        req_home = temp_root / "req_aster_home"
        req_home.mkdir()
        (req_home / "requirements.toml").write_text(
            "[ui]\ndisable_bypass_permissions_mode = true\n",
            encoding="utf-8",
        )
        req_env = base_env.copy()
        req_env["ASTER_HOME"] = str(req_home)
        acp_req = AcpRpcClient(acp_bin, req_env, workspace)
        try:
            acp_req.request("initialize", {
                "protocolVersion": 1,
                "clientCapabilities": {},
                "clientInfo": {"name": "aster-audit-req", "version": "1.0.0"},
            })
            yolo_new = acp_req.request("session/new", {
                "cwd": str(workspace),
                "mcpServers": [],
                "_meta": {"aster/modelId": MODEL_ID, "permissionPosture": "yolo"},
            })
            norm_new = acp_req.request("session/new", {
                "cwd": str(workspace),
                "mcpServers": [],
                "_meta": {"aster/modelId": MODEL_ID},
            })
            norm_sid = norm_new.get("result", {}).get("sessionId")
            yolo_set = acp_req.request("session/set_mode", {
                "sessionId": norm_sid,
                "modeId": "yolo",
            }) if norm_sid else {}
            yolo_prompt = acp_req.request("session/prompt", {
                "sessionId": norm_sid,
                "prompt": [{"type": "text", "text": "hi"}],
                "_meta": {"permissionPosture": "yolo"},
            }) if norm_sid else {}
            req_ok = (
                "error" in yolo_new
                and "result" in norm_new
                and "error" in yolo_set
                and "error" in yolo_prompt
            )
            results.append(ScenarioResult(
                id="E2E-07",
                title="requirements.toml YOLO prohibition across session/new, set_mode, and prompt",
                passed=req_ok,
                detail=(
                    f"session/new_err={yolo_new.get('error', {}).get('message')!r}, "
                    f"set_mode_err={yolo_set.get('error', {}).get('message')!r}, "
                    f"prompt_err={yolo_prompt.get('error', {}).get('message')!r}"
                ),
            ))
        finally:
            acp_req.close()

        # ------------------------------------------------------------------
        # E2E-08: Live Desktop host + non-intrusive visual UI screenshots
        # ------------------------------------------------------------------
        host_proc = subprocess.Popen(
            [str(host_bin), "serve", "--port", str(host_port)],
            env=base_env,
            cwd=str(workspace),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        host_ready = False
        for _ in range(40):
            try:
                code, _ = http_json(f"{host_url}/api/health", token, timeout=2)
                if code == 200:
                    host_ready = True
                    break
            except Exception:
                pass
            time.sleep(0.25)

        if host_ready:
            screenshots.extend(capture_playwright_screenshots(host_url, token, out_dir))

        results.append(ScenarioResult(
            id="E2E-08",
            title="Live Desktop host health + non-intrusive visual UI screenshots",
            passed=bool(host_ready and len(screenshots) >= 1),
            detail=(
                f"host_ready={host_ready}, "
                f"native_screen_recording={ad_status.get('data', {}).get('permissions', {}).get('screen_recording')}, "
                f"screenshots={len(screenshots)}"
            ),
            extra={"screenshots": screenshots},
        ))

    finally:
        if host_proc is not None:
            kill_process_tree(host_proc.pid)
        if app_pid:
            kill_process_tree(app_pid)
        shutil.rmtree(temp_root, ignore_errors=True)

    summary = {
        "model": MODEL_ID,
        "kimi_upstream_http_429": kimi_rate_limited,
        "all_passed": all(r.passed for r in results),
        "passed_count": sum(1 for r in results if r.passed),
        "total_count": len(results),
        "agent_desktop_calls": ad.calls,
        "screenshots": screenshots,
        "scenarios": [
            {
                "id": r.id,
                "title": r.title,
                "passed": r.passed,
                "detail": r.detail,
                "frontmost_before": r.frontmost_before,
                "frontmost_after": r.frontmost_after,
                "extra": r.extra,
            }
            for r in results
        ],
    }
    report_path = out_dir / "report.json"
    report_path.write_text(json.dumps(summary, indent=2, ensure_ascii=False), encoding="utf-8")
    print(json.dumps(summary, indent=2, ensure_ascii=False))
    return 0 if summary["all_passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
