"""Exercise the shipped pair in a disposable macOS Terminal window and PTY."""
import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shlex
import signal
import subprocess
import tempfile
import threading
import time

EVIDENCE = Path(__file__).resolve().parent
REPO = EVIDENCE.parents[3]
CHILD_NAME = "独立检查回执"
CHILD_PROMPT = "TUI-FIRA-CHILD-233"
OBJECTIVE = "复核中文窄屏与验证子任务"
FIRST_STEP = "核对恢复回执"
SECOND_STEP = "确认父任务继续"
READY = "中文终端回显完成"
START_WINDOW = """on run argv
tell application "Terminal"
  activate
  set t to do script ("exec /bin/sh " & quoted form of (item 1 of argv))
  set number of columns of t to 96
  set number of rows of t to 28
  set ident to tty of t
  repeat with w in windows
    repeat with candidate in tabs of w
      if tty of candidate is ident then return (id of w as text) & "|" & ident
    end repeat
  end repeat
end tell
end run"""


class Fixture(BaseHTTPRequestHandler):
    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        messages = request["messages"]
        system = str(messages[0].get("content", "")).lower()
        tools = [tool["function"]["name"] for tool in request.get("tools", [])]
        prompt = json.dumps([m for m in messages if m["role"] == "user"], ensure_ascii=False)
        reply = READY
        invocation = None
        if "pre-analysis assistant" in system or "you plan a durable goal" in system:
            label = "goal-plan"
            stages = [
                {"id": "verify", "description": FIRST_STEP, "success_criteria": "回执已核对"},
                {"id": "continue", "description": SECOND_STEP, "dependencies": ["verify"],
                 "success_criteria": "继续执行已确认"},
            ]
            if OBJECTIVE not in prompt:
                stages = []
                label = "ordinary-pre-analysis"
            reply = json.dumps({
                "intent": "plan" if stages else "GeneralPurpose",
                "requires_planning": bool(stages),
                "goal": {"description": OBJECTIVE, "success_criteria": ["验证完成"] if stages else []},
                "execution_plan": {"complexity": "Simple", "stages": stages, "required_tools": []},
                "optimized_input": OBJECTIVE,
            }, ensure_ascii=False)
        elif "generating the session title" in system:
            label, reply = "title", "恢复验收"
        elif "extract durable" in system:
            label, reply = "memory", '{"items":[]}'
        elif CHILD_PROMPT in prompt:
            label, reply = "child", "已查看合成工作区"
            self.server.child_started.set()
            self.server.release_child.wait(38)
        elif "Execute only the current admitted step `verify`" in prompt and "task" in tools and not any(
            m["role"] == "tool" and m.get("tool_call_id") == "fira-parallel" for m in messages
        ) and not self.server.child_started.is_set():
            label = "parent-dispatch"
            invocation = {"id": "fira-parallel", "type": "function", "function": {
                "name": "task",
                "arguments": json.dumps({"timeout_ms": 35000, "tasks": [
                    {"agent": "verification", "description": CHILD_NAME, "prompt": CHILD_PROMPT}
                ]}, ensure_ascii=False),
            }}
        else:
            label = "plain-reply"
        print("provider", label, "stream" if request.get("stream") else "nonstream", flush=True)
        stop = "tool_calls" if invocation else "stop"
        usage = {"prompt_tokens": 13, "completion_tokens": 5, "total_tokens": 18}
        if request.get("stream"):
            delta = {"role": "assistant", "content": reply} if not invocation else {
                "role": "assistant", "tool_calls": [{"index": 0, **invocation}]}
            rows = [{"choices": [{"index": 0, "delta": delta}]},
                    {"choices": [{"index": 0, "delta": {}, "finish_reason": stop}], "usage": usage}]
            response = "".join("data: " + json.dumps(row) + "\n\n" for row in rows) + "data: [DONE]\n\n"
            kind = "text/event-stream"
        else:
            message = {"role": "assistant", "content": reply if not invocation else None}
            if invocation:
                message["tool_calls"] = [invocation]
            response = json.dumps({"id": "fira-fixture", "object": "chat.completion", "usage": usage,
                                   "choices": [{"index": 0, "message": message, "finish_reason": stop}]})
            kind = "application/json"
        data = response.encode()
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        try:
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def log_message(self, *_):
        pass


def osa(body, *args):
    result = subprocess.run(["osascript", "-", *map(str, args)], input=body,
                            text=True, capture_output=True, timeout=10)
    if result.returncode:
        raise RuntimeError(result.stderr.strip())
    return result.stdout.strip()


def visual(pair, server, case, output, expect_flat, goal_status_rows=28):
    with tempfile.TemporaryDirectory(prefix="aster-fira-") as scratch:
        root = Path(scratch)
        workspace, profile = root / "workspace", root / "profile"
        workspace.mkdir()
        profile.mkdir()
        config = root / "fixture.acl"
        config.write_text(f'''providers "mock" {{
 base_url = "http://127.0.0.1:{server.server_port}/v1"
 api_key = "fixture"
 models "gpt" {{ name = "Recovery fixture" }}
}}
default_model = "mock/gpt"
''', encoding="utf-8")
        launcher, pid = (root / name for name in ("launch", "pid"))
        variables = {"TERM": "xterm-256color", "TERM_PROGRAM": "Apple_Terminal", "LANG": "en_US.UTF-8",
                     "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(profile),
                     "ASTER_HOME": str(profile / ".aster"), "GROK_HOME": str(profile / "grok"),
                     "ASTER_CONFIG": str(config), "ASTER_ACP_AGENT_BIN": str(pair / "aster-acp"),
                     "ASTER_DISABLE_CURSOR_ACCOUNT": "1", "ASTER_DISABLE_GROK_ACCOUNT": "1"}
        command = shlex.join(["/usr/bin/env", "-i", *(f"{k}={v}" for k, v in variables.items()),
                              str(pair / "aster"), "--no-plan", "--fullscreen", "--model", "mock/gpt",
                              "--allow", "*", "--permission-mode", "acceptEdits"])
        font = REPO / "scripts/terminal-fira-code.applescript"
        start_child = "echo $$ > " + shlex.quote(str(pid)) + "\nexec " + command
        launcher.write_text(f'''set -u
cd {shlex.quote(str(workspace))}
/bin/sh -c {shlex.quote(start_child)}
echo "Aster exit $?"
/bin/sleep 50
''', encoding="utf-8")
        window, tty = osa(START_WINDOW, launcher).split("|")

        def tell(action, value=""):
            script = """on run argv
tell application "Terminal"
  set w to window id (item 1 of argv as integer)
  set t to tab 1 of w
  if tty of t is not item 2 of argv then error "unexpected TTY"
  ACTION
end tell
end run""".replace("ACTION", action)
            return osa(script, window, tty, value)

        def send(text):
            tell('do script (item 3 of argv) in t\n  return "sent"', text)

        def wait(label, predicate, seconds=35):
            deadline = time.monotonic() + seconds
            while time.monotonic() < deadline:
                screen = tell("return contents of tab 1 of w as text")
                if predicate(screen):
                    print("PASS", label, flush=True)
                    return
                if "Aster exit " in screen:
                    break
                time.sleep(0.25)
            (output / ("terminal-" + label + "-unobserved.txt")).write_text(screen + "\n", encoding="utf-8")
            raise AssertionError(label + " not observed")

        def capture(label, cols, rows, required):
            tell("set number of columns of t to (item 3 of argv as integer)", cols)
            tell("set number of rows of t to (item 3 of argv as integer)", rows)
            want = f"FiraCode-Regular|{cols}|{rows}"
            assert tell('return (font name of t) & "|" & (number of columns of t as text) & "|" & (number of rows of t as text)') == want
            report = subprocess.check_output(["stty", "-f", tty, "size"], text=True).strip()
            assert report.split() == [str(rows), str(cols)], report
            wait(label, lambda frame: all(text in frame for text in required), 8)
            screen = tell("return contents of tab 1 of w as text")
            if expect_flat:
                rows_text = screen.splitlines()
                composer = next(i for i, line in enumerate(rows_text)
                                if "Queue a follow-up" in line or "Add a follow-up" in line)
                assert "▀" not in "".join(rows_text[max(0, composer - 1):composer + 2]), screen
            filename = f"terminal-{label}"
            (output / (filename + ".txt")).write_text(want + "\n" + screen + "\n", encoding="utf-8")
            subprocess.run(["screencapture", "-x", "-o", "-l" + window,
                            str(output / (filename + ".png"))], check=True, timeout=20)
            print(label, want, "stty", report, flush=True)

        try:
            assert subprocess.check_output(["osascript", str(font), tty], text=True, timeout=15).strip() == "FiraCode-Regular"
            wait("startup", lambda frame: "Type a message" in frame or "Do you trust the contents" in frame)
            if "Do you trust the contents" in tell("return contents of tab 1 of w as text"):
                send("y")
                wait("composer", lambda frame: "Type a message" in frame)
            if case in ("all", "basic"):
                send("请用一句话确认本地终端可以显示中文。")
                wait("chinese-reply", lambda frame: READY in frame)
                capture("chinese-wide", 96, 24, ("确认本地终端", READY))
                capture("chinese-narrow", 68, 24, ("确认本地终端", READY))
            if case in ("all", "goal"):
                send("/goal " + OBJECTIVE)
                wait("goal-start", lambda frame: FIRST_STEP in frame and "Tasks" in frame)
                wait("subagent-start", lambda frame: server.child_started.is_set() and CHILD_NAME in frame)
                running = (FIRST_STEP, "Tasks", "Subagent: " + CHILD_NAME, "Queue a follow-up")
                capture("goal-child-wide", 96, 28, running)
                capture("goal-child-narrow", 68, 18, running)
                server.release_child.set()
                wait("goal-settled", lambda frame: "Add a follow-up" in frame and "Queue a follow-up" not in frame)
                send("/goal status")
                capture("goal-status-after-resize", 96, goal_status_rows, (FIRST_STEP, "目标", "已完成 0/2"))
        finally:
            server.release_child.set()
            if pid.is_file():
                try:
                    os.kill(int(pid.read_text().strip()), signal.SIGTERM)
                except ProcessLookupError:
                    pass
            time.sleep(1)
            try:
                tell("close w")
            except (RuntimeError, subprocess.SubprocessError):
                pass


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("pair_directory", type=lambda p: Path(p).resolve())
    parser.add_argument("case", choices=["all", "basic", "goal"], default="all", nargs="?")
    parser.add_argument("--output", type=Path, default=EVIDENCE)
    parser.add_argument("--expect-flat", action="store_true")
    args = parser.parse_args()
    server = ThreadingHTTPServer(("127.0.0.1", 0), Fixture)
    server.child_started = threading.Event()
    server.release_child = threading.Event()
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        args.output.mkdir(parents=True, exist_ok=True)
        visual(args.pair_directory, server, args.case, args.output, args.expect_flat)
    finally:
        server.shutdown()
        server.server_close()
        thread.join()
