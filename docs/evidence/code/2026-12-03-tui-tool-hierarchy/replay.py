"""Replay an exploration group and an ordinary shell command in the shipped fullscreen TUI."""
import argparse
from http.server import ThreadingHTTPServer
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import threading

sys.dont_write_bytecode = True
parser = argparse.ArgumentParser()
parser.add_argument("repo", type=Path)
parser.add_argument("pair", type=Path)
parser.add_argument("decoder", type=Path)
parser.add_argument("out", type=Path)
parser.add_argument("--updated", action="store_true")
parser.add_argument("--check-stream", action="store_true")
args = parser.parse_args()
args.out.mkdir(parents=True, exist_ok=True)
module_path = args.repo / "docs/evidence/code/2026-12-03-tui-composer-padding/execution/replay.py"
spec = importlib.util.spec_from_file_location("execution_replay", module_path)
execution = importlib.util.module_from_spec(spec)
spec.loader.exec_module(execution)

class Provider(execution.Provider):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        messages = body["messages"]
        previous_tools = [m.get("tool_call_id") for m in messages if m["role"] == "tool"]
        calls = []
        if not previous_tools:
            calls = [
                execution.tool("read", {"file_path": "alpha-fixture.txt"}, "hierarchy-read-a"),
                execution.tool("read", {"file_path": "beta-报告.txt"}, "hierarchy-read-b"),
            ]
        elif len(previous_tools) < 3:
            calls = [
                execution.tool("bash", {"command": "./sample.sh"}, "hierarchy-command"),
            ]
        content = {"role": "assistant", "content": "TOOL-HIERARCHY-SETTLED" if not calls else None}
        stop = "tool_calls" if calls else "stop"
        if body.get("stream"):
            if calls:
                content["tool_calls"] = [{"index": i, **call} for i, call in enumerate(calls)]
            rows = [
                {"choices": [{"index": 0, "delta": content}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": stop}]},
            ]
            self.answer(200, "".join("data: " + json.dumps(row) + "\n\n" for row in rows) + "data: [DONE]\n\n", "text/event-stream")
        else:
            if calls:
                content["tool_calls"] = calls
            self.answer(200, {"id": "fixture", "choices": [{"index": 0, "message": content, "finish_reason": stop}]})

def has_all(*markers):
    return lambda screen: all(marker in screen for marker in markers)

def check_stream():
    with tempfile.TemporaryDirectory(prefix="aster-hierarchy-stream-") as directory, ThreadingHTTPServer(("127.0.0.1", 0), execution.Provider) as server:
        server.case = "stdout"
        server.requests = []
        with execution.Terminal(args.pair, args.decoder, Path(directory), args.out / "stdout", server.server_port, True, True, "fullscreen") as tui:
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                tui.wait("ready", has_all("Type a message"), timeout=10)
                tui.submit("Observe live output before the command finishes.")
                tui.wait("running-wide", lambda frame: execution.output_rows(frame, "LIVE-") == execution.ROWS[1:4], timeout=10)
                tui.resize(96, 28)
                tui.wait("running-medium", lambda frame: execution.output_rows(frame, "LIVE-") == execution.ROWS[2:4], timeout=8)
                (tui.root / ".fixture-release").touch()
                expected = execution.ROWS[:1] if args.updated else []
                completed = tui.wait("completed", lambda frame: "FIXTURE-DONE-stdout" in frame and execution.output_rows(frame, "LIVE-") == expected)
                assert ("4 more lines" in completed) == args.updated, completed
                _, updates = execution.bash_updates(tui.wire(), execution.TAIL)
                receipts = [update for update in updates if update.get("status") == "completed"]
                assert len(receipts) == 1 and receipts[0]["rawOutput"]["output"] == "\n".join(execution.ROWS) + "\n", receipts
                print("PASS live tail, completed preview and exact terminal output", flush=True)
            finally:
                server.shutdown()
                thread.join(timeout=3)

ids = [subprocess.check_output([args.pair / name, "--build-id"], text=True).strip() for name in ("aster", "aster-acp")]
assert ids[0] == ids[1], ids
with tempfile.TemporaryDirectory(prefix="aster-hierarchy-") as directory, ThreadingHTTPServer(("127.0.0.1", 0), Provider) as server:
    with execution.Terminal(args.pair, args.decoder, Path(directory), args.out / "group", server.server_port, True, True, "fullscreen") as tui:
        (tui.workspace / "alpha-fixture.txt").write_text("sample alpha\n", encoding="utf-8")
        (tui.workspace / "beta-报告.txt").write_text("sample beta\n", encoding="utf-8")
        script = tui.workspace / "sample.sh"
        script.write_text("#!/bin/sh\nprintf '%s\\n' PROOF-FIRST PROOF-SECOND PROOF-THIRD PROOF-FOURTH PROOF-FIFTH\n", encoding="utf-8")
        script.chmod(0o700)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            tui.wait("ready", has_all("Type a message"), timeout=10)
            tui.submit("Inspect the test inputs and run the supplied check.")
            settled = tui.wait("collapsed", has_all("TOOL-HIERARCHY-SETTLED", "Read 2 files"))
            assert "alpha-fixture.txt" not in settled and "beta-报告.txt" not in settled, settled
            assert ("PROOF-FIRST" in settled) == args.updated, settled
            assert ("3 more lines" in settled) == args.updated, settled
            assert "PROOF-FIFTH" not in settled, settled
            tui.focus_scrollback()
            tui.keys(b"g")
            tui.pump()
            tui.keys(b"j")
            tui.pump()
            tui.keys(b"e")
            expanded = tui.wait("expanded", has_all("Read 2 files", "alpha-fixture.txt", "beta-报告.txt"), timeout=8)
            child_rows = [row for row in expanded.splitlines() if any(marker in row for marker in ("alpha-fixture.txt", "beta-报告.txt"))]
            assert len(child_rows) == 2, child_rows
            assert ("├" in child_rows[0] and "└" in child_rows[1]) == args.updated, expanded
            tui.resize(68, 18)
            narrow = tui.wait("expanded-narrow", has_all("Read 2 files", "alpha-fixture.txt", "beta-报告.txt"), timeout=8)
            assert "PROOF-FIRST" not in narrow, narrow
            if args.updated:
                assert "├" in narrow and "└" in narrow, narrow
            tui.resize(140, 40)
            tui.keys(b"G")
            tui.pump()
            tui.keys(b"k")
            tui.pump()
            tui.keys(b"e")
            tui.wait("command-open", has_all("PROOF-THIRD", "PROOF-FOURTH", "PROOF-FIFTH"), timeout=8)
            print("PASS", ids[0], "expanded child hierarchy, narrow width, completed command and hidden output", flush=True)
        finally:
            server.shutdown()
            thread.join(timeout=3)

if args.check_stream:
    check_stream()
