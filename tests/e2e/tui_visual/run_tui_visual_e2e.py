#!/usr/bin/env python3
"""Unified Aster TUI E2E visual & Bombadil verification runner (S1-S6)."""

from __future__ import annotations

import argparse
import http.server
import json
import os
import re
import shutil
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(Path(__file__).resolve().parent))

from non_intrusive_terminal import NonIntrusiveTuiSession  # noqa: E402
from visual_audit import analyze_png, frame_diff_ratio, write_html_gallery  # noqa: E402

ESC = "\x1b"
DOWN = "\x1b[B"
TAB = "\t"
CTRL_C = "\x03"
PGUP = "\x1b[5~"
PGDN = "\x1b[6~"


def _start_deterministic_llm() -> tuple[socketserver.ThreadingTCPServer, int]:
    """Local deterministic SSE mock OpenAI server for S1-S5 visual capture."""

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args: Any) -> None:
            pass

        def do_POST(self) -> None:
            length = int(self.headers.get("Content-Length", "0"))
            body = json.loads(self.rfile.read(length).decode("utf-8"))
            msgs = body.get("messages") or []
            user_text = ""
            for m in reversed(msgs):
                if m.get("role") == "user":
                    user_text = str(m.get("content", ""))
                    break

            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()

            if "MarkdownVisual" in user_text:
                reply = (
                    "# 视觉渲染验证报告\n\n"
                    "- **中文排版**：你好，Aster TUI 宽字符对齐测试 🧑🏽‍💻\n"
                    "- **代码高亮**：\n\n"
                    "```rust\n"
                    "fn verify_tui(cols: usize) -> bool {\n"
                    "    cols >= 80 // 边框与配色校验\n"
                    "}\n"
                    "```\n\n"
                    "| 模块 | 状态 | 备注 |\n"
                    "| --- | --- | --- |\n"
                    "| Welcome | PASS | Logo + 轨道动画 |\n"
                    "| HelpPage | PASS | 29 个面板全覆盖 |\n"
                )
            else:
                reply = f"VisualMockOK: received `{user_text[:40]}`"

            chunks = [
                {"id": "c1", "object": "chat.completion.chunk", "choices": [{"index": 0, "delta": {"role": "assistant", "content": reply}, "finish_reason": None}]},
                {"id": "c1", "object": "chat.completion.chunk", "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                {"id": "c1", "object": "chat.completion.chunk", "choices": [], "usage": {"prompt_tokens": 120, "completion_tokens": 64, "total_tokens": 184}},
            ]
            for ch in chunks:
                self.wfile.write(f"data: {json.dumps(ch, ensure_ascii=False)}\n\n".encode("utf-8"))
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()

    server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Handler)
    port = server.server_address[1]
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server, port


def _write_mock_config(path: Path, port: int) -> None:
    path.write_text(
        'default_model = "local/visual-mock"\n'
        'providers "local" {\n'
        '  api_key = "mock-key"\n'
        f'  base_url = "http://127.0.0.1:{port}/v1"\n'
        '  models "visual-mock" {\n'
        '    name = "Visual Mock"\n'
        '  }\n'
        '}\n',
        encoding="utf-8",
    )
    os.chmod(path, 0o600)


def _write_live_config(path: Path, model: str) -> None:
    src = Path.home() / ".aster" / "config.acl"
    if not src.exists():
        raise FileNotFoundError(f"Missing {src} for live model verification")
    text = src.read_text(encoding="utf-8")
    text = re.sub(r'(?m)^default_model\s*=\s*".*?"', f'default_model = "{model}"', text)
    path.write_text(text, encoding="utf-8")
    os.chmod(path, 0o600)


def _capture_step(
    sess: NonIntrusiveTuiSession,
    out_dir: Path,
    idx: int,
    name: str,
    prev_png: Path | None = None,
    expect_change: bool = True,
) -> tuple[dict[str, Any], Path]:
    png = out_dir / f"{idx:02d}_{name}.png"
    meta = sess.screenshot(png)
    metrics = analyze_png(png)
    diff = frame_diff_ratio(prev_png, png) if prev_png and prev_png.exists() else None
    ok = bool(metrics["non_blank"]) and (not meta["stole_focus"]) and (not expect_change or diff is None or diff >= 0.001)
    rec = {
        "name": name,
        "ok": ok,
        "diff_from_prev": diff,
        "metrics": metrics,
        **meta,
    }
    print(
        f"  [{'PASS' if ok else 'FAIL'}] {idx:02d}_{name} "
        f"({meta['rows']}x{meta['cols']}, bg={metrics['bg_luma']}, std={metrics['std_luma']}, "
        f"fg={metrics['fg_ratio']}, diff={diff}, stole_focus={meta['stole_focus']})",
        flush=True,
    )
    return rec, png


def run_visual_mock(aster_bin: Path, acp_bin: Path, out_dir: Path) -> int:
    """S1-S5: Non-intrusive visual capture & pixel audit across all TUI pages, panels, themes, and sizes."""
    out_dir.mkdir(parents=True, exist_ok=True)
    server, port = _start_deterministic_llm()
    tmp = Path(tempfile.mkdtemp(prefix="aster-vis-mock-"))
    try:
        ws = tmp / "ws"
        ws.mkdir()
        (ws / "README.md").write_text("# Demo Workspace\n", encoding="utf-8")
        (ws / "app.py").write_text("def greet():\n    return 'hello'\n", encoding="utf-8")
        cfg = tmp / "mock.acl"
        _write_mock_config(cfg, port)

        sess = NonIntrusiveTuiSession(aster_bin, acp_bin, ws, cfg, rows=36, cols=120)
        records: list[dict[str, Any]] = []
        prev: Path | None = None
        idx = 1

        try:
            sess.start()
            assert sess.wait_for("Type a message", timeout=20.0), "Welcome screen did not render"

            # S1: Welcome screen
            rec, prev = _capture_step(sess, out_dir, idx, "s1_welcome_dark_120x36", prev, expect_change=False)
            records.append(rec); idx += 1

            # S1: Theme picker -> Light -> Contrast -> Dark
            sess.send("/theme\r")
            time.sleep(0.5)
            rec, prev = _capture_step(sess, out_dir, idx, "s1_theme_picker", prev)
            records.append(rec); idx += 1

            sess.send(DOWN + "\r")  # Light
            time.sleep(0.5)
            rec, prev = _capture_step(sess, out_dir, idx, "s1_welcome_light", prev)
            records.append(rec); idx += 1

            sess.send("/theme\r")
            time.sleep(0.4)
            sess.send(DOWN + DOWN + "\r")  # Contrast
            time.sleep(0.5)
            rec, prev = _capture_step(sess, out_dir, idx, "s1_welcome_contrast", prev)
            records.append(rec); idx += 1

            sess.send("/theme\r")
            time.sleep(0.4)
            sess.send("\x1b[A\x1b[A\r")  # Restore Dark
            time.sleep(0.5)

            # S3: @ File Picker
            sess.send("@")
            time.sleep(0.5)
            rec, prev = _capture_step(sess, out_dir, idx, "s3_file_picker_at", prev)
            records.append(rec); idx += 1
            sess.send(ESC + CTRL_C)
            time.sleep(0.3)

            # S3: /model Picker
            sess.send("/model\r")
            time.sleep(0.5)
            rec, prev = _capture_step(sess, out_dir, idx, "s3_model_picker", prev)
            records.append(rec); idx += 1
            sess.send(ESC + CTRL_C)
            time.sleep(0.3)

            # S4: Key HelpPage & modal panels
            panels = [
                ("s4_help_commands", "/help\r", False),
                ("s4_help_shortcuts", TAB, True),
                ("s4_settings", "/settings\r", False),
                ("s4_usage", "/usage\r", False),
                ("s4_doctor", "/doctor\r", False),
                ("s4_tutorial", "/tutorial\r", False),
                ("s4_guides", "/guides\r", False),
                ("s4_release_notes", "/release-notes\r", False),
                ("s4_view_plan", "/view-plan\r", False),
                ("s4_providers_config", "/config\r", False),
                ("s4_agents_roles", "/agents\r", False),
                ("s4_privacy", "/privacy\r", False),
                ("s4_login", "/login\r", False),
                ("s4_feedback", "/feedback\r", False),
                ("s4_announcements", "/announcements\r", False),
                ("s4_burst_gboom", "/gboom\r", False),
                ("s4_init", "/init\r", False),
                ("s4_import_claude", "/import-claude\r", False),
            ]
            for pname, keys, keep_open in panels:
                if not keep_open:
                    sess.send(ESC)
                    time.sleep(0.2)
                sess.send(keys)
                time.sleep(0.5)
                rec, prev = _capture_step(sess, out_dir, idx, pname, prev)
                records.append(rec); idx += 1
            sess.send(ESC + CTRL_C)
            time.sleep(0.4)

            # S2: Rich Markdown + Code + Table + CJK rendering
            sess.clear_buffer()
            sess.send("MarkdownVisual\r")
            assert sess.wait_for("HelpPage", timeout=25.0), (
                f"MarkdownVisual turn did not render table; tail={sess.recent_text(1024)!r}"
            )
            time.sleep(0.5)
            rec, prev = _capture_step(sess, out_dir, idx, "s2_chat_markdown_table_code_120x36", prev)
            records.append(rec); idx += 1

            # S5: Compact 80x24 resize check + 96x28 resize + PageUp scroll check
            sess.resize(24, 80)
            time.sleep(0.5)
            rec, prev = _capture_step(sess, out_dir, idx, "s5_chat_compact_80x24", prev, expect_change=False)
            records.append(rec); idx += 1

            sess.resize(28, 96)
            time.sleep(0.4)
            sess.send(PGUP)
            time.sleep(0.4)
            rec, prev = _capture_step(sess, out_dir, idx, "s5_chat_resized_pgup_96x28", prev, expect_change=False)
            records.append(rec); idx += 1
        finally:
            sess.close()

        gallery = write_html_gallery(out_dir, records, "Aster TUI S1-S5 Visual Verification (Non-Intrusive agent-desktop)")
        passed = sum(1 for r in records if r["ok"])
        print(f"\nVisual Mock Summary: {passed}/{len(records)} PASS | Gallery: {gallery}", flush=True)
        return 0 if passed == len(records) else 1
    finally:
        server.shutdown()
        shutil.rmtree(tmp, ignore_errors=True)


def run_visual_live(aster_bin: Path, acp_bin: Path, out_dir: Path, model: str) -> int:
    """S6: Live local/glimmer-1.5-30b real streaming visual UI rendering verification."""
    out_dir.mkdir(parents=True, exist_ok=True)
    tmp = Path(tempfile.mkdtemp(prefix="aster-vis-live-"))
    try:
        ws = tmp / "ws"
        ws.mkdir()
        (ws / "demo.py").write_text("def add(a, b):\n    return a - b\n", encoding="utf-8")
        cfg = tmp / "live.acl"
        _write_live_config(cfg, model)

        sess = NonIntrusiveTuiSession(aster_bin, acp_bin, ws, cfg, rows=36, cols=120)
        records: list[dict[str, Any]] = []
        prev: Path | None = None
        idx = 1

        try:
            sess.start()
            assert sess.wait_for("Type a message", timeout=25.0), "Welcome screen did not render"
            rec, prev = _capture_step(sess, out_dir, idx, "s6_01_live_welcome", prev, expect_change=False)
            records.append(rec); idx += 1

            # Scenario 1: Rich Markdown + Code + Table + CJK from live local/glimmer-1.5-30b
            sess.clear_buffer()
            sess.send("用中文简短回复，包含一个三级标题、一段3行Python代码块和一个2行Markdown表格，不要调用工具。")
            time.sleep(0.25)
            sess.send("\r")
            assert sess.wait_for("Worked for ", timeout=180.0), (
                f"Live Markdown turn timed out; tail={sess.recent_text(1024)!r}"
            )
            time.sleep(0.6)
            rec, prev = _capture_step(sess, out_dir, idx, "s6_02_live_markdown_code_table", prev)
            records.append(rec); idx += 1

            # Scenario 2: Live tool call (read + edit demo.py) with Diff rendering
            sess.clear_buffer()
            sess.send("读取 demo.py 并把 a - b 修复为 a + b，然后简短总结修改结果。")
            time.sleep(0.25)
            sess.send("\r")
            # Wait for turn to enter active streaming ("Queue a follow-up" / "Running tool") then finish ("Add a follow-up")
            deadline = time.monotonic() + 360.0
            approved_perm = False
            saw_active = False
            captured_running = False
            while time.monotonic() < deadline:
                txt = sess.recent_plain_text()
                if "Queue a follow-up" in txt or "Running tool" in txt:
                    saw_active = True
                if "Permission requested:" in txt and not approved_perm:
                    rec, prev = _capture_step(sess, out_dir, idx, "s6_03_live_permission_modal", prev)
                    records.append(rec); idx += 1
                    sess.send("1")  # Approve once
                    approved_perm = True
                    time.sleep(0.5)
                if "Running tool" in txt and not captured_running:
                    rec, prev = _capture_step(sess, out_dir, idx, "s6_03_live_tool_running", prev)
                    records.append(rec); idx += 1
                    captured_running = True
                if saw_active and "Add a follow-up" in txt:
                    break
                time.sleep(0.5)
            assert saw_active and "Add a follow-up" in sess.recent_plain_text(), (
                f"Live tool/diff turn did not finish; saw_active={saw_active}, tail={sess.recent_plain_text(1024)!r}"
            )
            time.sleep(0.6)
            demo_after = (ws / "demo.py").read_text(encoding="utf-8")
            print(f"  [INFO] demo.py after live edit: {demo_after!r}", flush=True)
            rec, prev = _capture_step(sess, out_dir, idx, "s6_04_live_tool_diff_done", prev)
            records.append(rec); idx += 1

            # Scenario 3: Resize under live transcript + PageUp scroll
            sess.resize(28, 96)
            time.sleep(0.5)
            rec, prev = _capture_step(sess, out_dir, idx, "s6_05_live_resized_96x28", prev, expect_change=False)
            records.append(rec); idx += 1

            sess.send(PGUP)
            time.sleep(0.4)
            rec, prev = _capture_step(sess, out_dir, idx, "s6_06_live_scroll_pgup", prev, expect_change=False)
            records.append(rec); idx += 1
        finally:
            sess.close()

        gallery = write_html_gallery(out_dir, records, f"Aster TUI S6 Live Visual Verification ({model})")
        passed = sum(1 for r in records if r["ok"])
        print(f"\nVisual Live Summary ({model}): {passed}/{len(records)} PASS | Gallery: {gallery}", flush=True)
        return 0 if passed == len(records) else 1
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main() -> int:
    parser = argparse.ArgumentParser(description="Aster TUI Bombadil + Non-Intrusive Visual E2E Runner")
    parser.add_argument("--phase", choices=["bombadil", "visual-mock", "visual-live", "all"], required=True)
    parser.add_argument("--pair", type=Path, required=True, help="Directory containing aster and aster-acp")
    parser.add_argument("--model", default="local/glimmer-1.5-30b")
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()

    aster_bin = args.pair / "aster"
    acp_bin = args.pair / "aster-acp"
    if not aster_bin.exists() or not acp_bin.exists():
        raise FileNotFoundError(f"Expected paired aster and aster-acp under {args.pair}")

    rc = 0
    if args.phase in ("bombadil", "all"):
        cmd = [
            sys.executable,
            str(ROOT / "scripts/kact/k_bombadil_tui_matrix.py"),
            "--pair", str(args.pair),
            "--out", str(args.out / "bombadil"),
        ]
        rc |= subprocess.run(cmd, check=False).returncode
    if args.phase in ("visual-mock", "all"):
        rc |= run_visual_mock(aster_bin, acp_bin, args.out / "visual-mock")
    if args.phase in ("visual-live", "all"):
        rc |= run_visual_live(aster_bin, acp_bin, args.out / "visual-live", args.model)
    return 0 if rc == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
