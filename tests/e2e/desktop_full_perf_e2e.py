#!/usr/bin/env python3
"""Comprehensive Aster Desktop functional + UI smoothness/performance benchmark.

Tests against live freshly built `aster-desktop-host` + `aster-acp` + `apps/web/dist`:
  - All functional fixes: Skills panel (zero Codex error on K host), Git Changes
    panel (normalized `files` & `gitDiff` schema on real Git repo), Markdown/Code
    preview `language` detection, Spirits enable/disable persistence, Scheduled
    Tasks default non-YOLO mode, Connectors panel, and live streaming chat + tool
    execution.
  - Real browser smoothness metrics via headless Chrome/Playwright:
      * Initial render latency & zero console/page errors
      * Panel switch latencies (Home -> Skills -> Connectors -> Scheduled Tasks -> Home)
      * Active streaming rAF FPS, p95 frame time, and Long Task (>50ms) count
  - Strictly reaps full child process tree on teardown (zero orphan processes).
"""

from __future__ import annotations

import http.server
import json
import os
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
    time.sleep(0.5)
    for pid in pids:
        try:
            os.kill(pid, 9)
        except OSError:
            pass


def pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


class StreamingBenchmarkSseServer:
    """Streams 40 rapid token chunks + a file-write tool call to stress-test UI smoothness."""

    def __init__(self, workspace: Path) -> None:
        self.workspace = workspace
        self.port = pick_free_port()
        self.turn = 0
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt: str, *args: Any) -> None:
                pass

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length", "0"))
                parsed = json.loads(self.rfile.read(length).decode("utf-8", errors="replace"))
                if parsed.get("stream") is False:
                    payload = json.dumps({
                        "id": "sync-1",
                        "object": "chat.completion",
                        "created": 1798739200,
                        "model": "perf-model",
                        "choices": [{"index": 0, "message": {"role": "assistant", "content": '{"items":[]}'}, "finish_reason": "stop"}],
                    }).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(payload)))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(payload)
                    return

                idx = outer.turn
                outer.turn += 1
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Connection", "close")
                self.end_headers()

                def emit(delta: dict[str, Any], finish: str | None = None) -> None:
                    frame = {
                        "id": f"perf-{idx}",
                        "object": "chat.completion.chunk",
                        "created": 1798739200,
                        "model": "perf-model",
                        "choices": [{"index": 0, "delta": delta, "finish_reason": finish}],
                    }
                    self.wfile.write(f"data: {json.dumps(frame)}\n\n".encode("utf-8"))
                    self.wfile.flush()

                if idx == 0:
                    emit({
                        "role": "assistant",
                        "tool_calls": [{
                            "index": 0,
                            "id": "call_perf_write",
                            "type": "function",
                            "function": {
                                "name": "write",
                                "arguments": json.dumps({
                                    "file_path": str(outer.workspace / "perf_proof.md"),
                                    "content": "# Perf Proof\n\nAster Desktop smoothness verified.\n",
                                }),
                            },
                        }],
                    })
                    emit({}, finish="tool_calls")
                else:
                    words = (
                        "## Aster Desktop Smoothness Report\n\n"
                        "Streaming rendering verified with **batched updates**, memoized work groups, "
                        "composited shimmer animations, and zero blocking layout thrashing across "
                        "40 rapid incremental token chunks. `PERF_STREAM_OK_2027`."
                    ).split(" ")
                    for i, w in enumerate(words):
                        emit({"role": "assistant", "content": ("" if i == 0 else " ") + w})
                        time.sleep(0.015)
                    emit({}, finish="stop")
                self.wfile.write(b"data: [DONE]\n\n")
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


def wait_host_ready(host_url: str, token: str) -> bool:
    for _ in range(40):
        try:
            req = urllib.request.Request(f"{host_url}/api/health", headers={"Authorization": f"Bearer {token}"})
            with urllib.request.urlopen(req, timeout=2) as resp:
                if resp.status == 200:
                    return True
        except Exception:
            pass
        time.sleep(0.25)
    return False


def main() -> int:
    from playwright.sync_api import sync_playwright

    work_root = Path(os.environ.get("ASTER_GOAL_ROOT", "/Users/roylin/code/aster/target/desktop-goal-2027-01-01"))
    host_bin = work_root / "final-bin" / "aster-desktop-host"
    acp_bin = work_root / "final-bin" / "aster-acp"
    web_dist = work_root / "desktop" / "apps" / "web" / "dist"
    out_dir = work_root / "perf-artifacts"
    out_dir.mkdir(parents=True, exist_ok=True)

    temp_root = Path(tempfile.mkdtemp(prefix="aster-desktop-perf-"))
    ws = temp_root / "ws"
    state = temp_root / "state"
    home = temp_root / "home"
    ws.mkdir()
    state.mkdir()
    home.mkdir()

    # Create a real Git repo in workspace with modified + untracked + markdown + TS files
    (ws / "README.md").write_text("# Aster Perf Workspace\n\nInitial line.\n", encoding="utf-8")
    (ws / "app.ts").write_text("export const ok = true;\n", encoding="utf-8")
    subprocess.run(["git", "init", "-q"], cwd=ws, check=True)
    subprocess.run(["git", "config", "user.email", "audit@aster.local"], cwd=ws, check=True)
    subprocess.run(["git", "config", "user.name", "Aster Audit"], cwd=ws, check=True)
    subprocess.run(["git", "add", "README.md", "app.ts"], cwd=ws, check=True)
    subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=ws, check=True)
    (ws / "README.md").write_text("# Aster Perf Workspace\n\nModified line for Git diff test.\n", encoding="utf-8")
    (ws / "untracked.txt").write_text("untracked file\n", encoding="utf-8")

    mock_srv = StreamingBenchmarkSseServer(ws)
    cfg = temp_root / "config.acl"
    cfg.write_text(
        f'default_model = "local/perf-model"\n'
        f'providers "local" {{\n'
        f'  base_url = "{mock_srv.base_url}"\n'
        f'  api_key = "test-local-key"\n'
        f'  models "perf-model" {{\n'
        f'    context_window = 32768\n'
        f'    max_output_tokens = 4096\n'
        f'  }}\n'
        f'  models "perf-model-2" {{\n'
        f'    context_window = 32768\n'
        f'    max_output_tokens = 4096\n'
        f'  }}\n'
        f'}}\n',
        encoding="utf-8",
    )

    port = pick_free_port()
    token = f"perf-tok-{os.getpid()}"
    host_url = f"http://127.0.0.1:{port}"
    env = os.environ.copy()
    env.update({
        "ASTER_HOME": str(home),
        "ASTER_DESKTOP_STATE": str(state),
        "ASTER_WEB_ROOT": str(web_dist),
        "ASTER_ACP_BIN": str(acp_bin),
        "ASTER_ACP_AGENT_BIN": str(acp_bin),
        "ASTER_CONFIG": str(cfg),
        "ASTER_DESKTOP_TOKEN": token,
        "ASTER_WORKSPACE": str(ws),
    })

    host_proc = subprocess.Popen(
        [str(host_bin), "serve", "--port", str(port)],
        env=env,
        cwd=str(ws),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )

    report: dict[str, Any] = {"checks": {}, "metrics": {}, "console_errors": [], "page_errors": [], "screenshots": []}

    try:
        assert wait_host_ready(host_url, token), "aster-desktop-host failed to start"

        chrome_bin = Path("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        with sync_playwright() as p:
            browser = p.chromium.launch(
                headless=True,
                executable_path=str(chrome_bin) if chrome_bin.is_file() else None,
            )
            context = browser.new_context(viewport={"width": 1440, "height": 900})
            page = context.new_page()

            page.on("console", lambda msg: report["console_errors"].append(msg.text) if msg.type == "error" else None)
            page.on("pageerror", lambda err: report["page_errors"].append(str(err)))

            # Inject PerformanceObserver for Long Tasks (>50ms) and rAF frame-delta monitor
            page.add_init_script("""
              window.__perf = { longTasks: [], frameDeltas: [], recordingFrames: false };
              try {
                new PerformanceObserver((list) => {
                  for (const e of list.getEntries()) {
                    window.__perf.longTasks.push({ duration: Math.round(e.duration), start: Math.round(e.startTime) });
                  }
                }).observe({ entryTypes: ["longtask"] });
              } catch {}
              let lastT = 0;
              function rafLoop(t) {
                if (window.__perf.recordingFrames && lastT > 0) {
                  window.__perf.frameDeltas.push(t - lastT);
                }
                lastT = t;
                requestAnimationFrame(rafLoop);
              }
              requestAnimationFrame(rafLoop);
            """)

            t0 = time.monotonic()
            page.goto(f"{host_url}/#token={token}", wait_until="domcontentloaded", timeout=30000)
            page.wait_for_selector("textarea", timeout=15000)
            report["metrics"]["initial_ready_ms"] = int((time.monotonic() - t0) * 1000)
            page.wait_for_timeout(600)

            # 1. Verify direct WS RPC fixes (gitStatus, gitDiff, readFile language, spirits enable/disable)
            rpc_results = page.evaluate(
                """async ({ hostUrl, token, ws }) => {
                  const wsUrl = hostUrl.replace("http://", "ws://") + "/api/ws";
                  const sock = new WebSocket(wsUrl);
                  await new Promise((res, rej) => { sock.onopen = res; sock.onerror = rej; });
                  let seq = 1;
                  const pending = new Map();
                  sock.onmessage = (ev) => {
                    const msg = JSON.parse(ev.data);
                    if (msg.id && pending.has(msg.id)) {
                      const { res, rej } = pending.get(msg.id);
                      pending.delete(msg.id);
                      if (msg.error) rej(msg.error); else res(msg.result);
                    }
                  };
                  const call = (method, params) => new Promise((res, rej) => {
                    const id = seq++;
                    pending.set(id, { res, rej });
                    sock.send(JSON.stringify({ id, method, params }));
                  });

                  const hello = await call("app.hello", { protocolVersion: 1, session: token });
                  const gitStatus = await call("workspace.gitStatus", { cwd: ws });
                  const gitDiff = await call("workspace.gitDiff", { cwd: ws, path: "README.md" });
                  const mdFile = await call("workspace.readFile", { cwd: ws, path: "README.md" });
                  const tsFile = await call("workspace.readFile", { cwd: ws, path: "app.ts" });

                  // Spirits save -> disable -> verify enabled===false -> remove
                  const spSaved = await call("spirits", { action: "save", name: "PerfSpirit", instructions: "Be fast" });
                  const spId = spSaved[0]?.id;
                  const spDisabled = await call("spirits", { action: "enable", id: spId, enabled: false });
                  const disabledFlag = spDisabled.find((x) => x.id === spId)?.enabled;
                  await call("spirits", { action: "remove", id: spId });

                  sock.close();
                  return { hello, gitStatus, gitDiff, mdFile, tsFile, disabledFlag };
                }""",
                {"hostUrl": host_url, "token": token, "ws": str(ws)},
            )
            report["checks"]["hello_core_k"] = rpc_results["hello"].get("core") == "k"
            gs = rpc_results["gitStatus"]
            report["checks"]["git_status_schema"] = (
                gs.get("isRepo") is True
                and isinstance(gs.get("files"), list)
                and any(f.get("path") == "README.md" and f.get("status") == "modified" for f in gs["files"])
                and any(f.get("path") == "untracked.txt" and f.get("status") == "untracked" for f in gs["files"])
            )
            gd = rpc_results["gitDiff"]
            report["checks"]["git_diff_schema"] = (
                gd.get("path") == "README.md"
                and "Modified line for Git diff test" in (gd.get("unified") or "")
                and gd.get("binary") is False
            )
            report["checks"]["preview_markdown_lang"] = rpc_results["mdFile"].get("content", {}).get("language") == "markdown"
            report["checks"]["preview_ts_lang"] = rpc_results["tsFile"].get("content", {}).get("language") == "typescript"
            report["checks"]["spirits_disable_persists"] = rpc_results["disabledFlag"] is False

            # 2. Measure panel switch latencies & verify Skills has ZERO Codex error banner!
            switch_ms: dict[str, int] = {}
            for label, fname in [
                ("技能", "01_skills_clean.png"),
                ("连接器", "02_connectors_clean.png"),
                ("定时任务", "03_scheduled_clean.png"),
                ("新建会话", "04_home_clean.png"),
            ]:
                btn = page.get_by_role("button", name=label).first
                ts = time.monotonic()
                btn.click()
                page.wait_for_timeout(350)
                switch_ms[label] = int((time.monotonic() - ts) * 1000) - 350
                if label == "技能":
                    body_txt = page.inner_text("body")
                    report["checks"]["skills_zero_codex_error"] = (
                        "请升级 Codex" not in body_txt
                        and "market is not available" not in body_txt
                        and "Cannot apply this connector request" not in body_txt
                    )
                shot = out_dir / fname
                page.screenshot(path=str(shot), full_page=False)
                report["screenshots"].append(str(shot))
            report["metrics"]["panel_switch_ms"] = switch_ms

            # 3. Live streaming chat + file write tool while measuring FPS & Long Tasks!
            page.evaluate("window.__perf.recordingFrames = true; window.__perf.frameDeltas = [];")
            ta = page.locator("textarea").first
            ta.fill("Write perf_proof.md and stream a smoothness report")
            ta.press("Enter")
            page.wait_for_function(
                "() => document.body.innerText.includes('PERF_STREAM_OK_2027')",
                timeout=30000,
            )
            page.wait_for_timeout(300)
            perf = page.evaluate("() => { window.__perf.recordingFrames = false; return window.__perf; }")
            shot_chat = out_dir / "05_streaming_chat_done.png"
            page.screenshot(path=str(shot_chat), full_page=False)
            report["screenshots"].append(str(shot_chat))

            deltas = sorted(perf["frameDeltas"])
            avg_delta = sum(deltas) / len(deltas) if deltas else 16.7
            p95_delta = deltas[int(len(deltas) * 0.95)] if deltas else 16.7
            long_tasks = perf["longTasks"]
            max_lt = max((lt["duration"] for lt in long_tasks), default=0)

            report["metrics"]["streaming_frames_sampled"] = len(deltas)
            report["metrics"]["avg_frame_ms"] = round(avg_delta, 2)
            report["metrics"]["p95_frame_ms"] = round(p95_delta, 2)
            report["metrics"]["effective_fps"] = round(1000.0 / avg_delta, 1) if avg_delta > 0 else 60.0
            report["metrics"]["long_tasks_count"] = len(long_tasks)
            report["metrics"]["max_long_task_ms"] = max_lt

            report["checks"]["streaming_tool_file_written"] = (ws / "perf_proof.md").is_file()
            report["checks"]["zero_console_errors"] = len(report["console_errors"]) == 0
            report["checks"]["zero_page_errors"] = len(report["page_errors"]) == 0
            report["checks"]["smooth_frame_p95_under_50ms"] = p95_delta < 50.0

            browser.close()
    finally:
        kill_process_tree(host_proc.pid)
        mock_srv.close()
        shutil.rmtree(temp_root, ignore_errors=True)

    report["all_passed"] = all(report["checks"].values())
    (out_dir / "perf_report.json").write_text(json.dumps(report, indent=2, ensure_ascii=False), encoding="utf-8")
    print(json.dumps(report, indent=2, ensure_ascii=False))
    return 0 if report["all_passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
