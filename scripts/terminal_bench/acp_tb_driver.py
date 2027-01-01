#!/usr/bin/env python3
"""Zero-dependency stdlib Python 3 ACP JSON-RPC driver for `aster-acp --unattended`.

Speaks ACP Protocol V1 over stdio (`initialize` -> `session/new` -> `session/prompt`),
drains stderr to a log file (preventing pipe deadlocks), records all ACP events to
`acp-events.jsonl`, and summarizes `/logs/agent/aster.result.json`.
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Any

TERMINAL_BENCH_RESULT_SCHEMA = "aster.code.terminal-bench-result.v1"


def _send(proc: subprocess.Popen[str], payload: dict[str, Any]) -> None:
    assert proc.stdin is not None
    proc.stdin.write(json.dumps(payload, ensure_ascii=False) + "\n")
    proc.stdin.flush()


def _select_allow_option(params: dict[str, Any]) -> dict[str, Any]:
    options = params.get("options") or []
    for option in options:
        if isinstance(option, dict) and option.get("kind") == "allow_once":
            option_id = option.get("optionId")
            if isinstance(option_id, str) and option_id:
                return {"outcome": "selected", "optionId": option_id}
    for option in options:
        if isinstance(option, dict):
            option_id = option.get("optionId")
            if isinstance(option_id, str) and option_id:
                return {"outcome": "selected", "optionId": option_id}
    return {"outcome": "cancelled"}


def _build_argv(args: argparse.Namespace) -> list[str]:
    cmd = [
        args.binary,
        "--unattended",
        "--cwd",
        args.cwd,
        "--config",
        args.config,
        "--result-file",
        args.result_file,
        "--max-execution-ms",
        str(args.max_execution_ms),
    ]
    if args.model:
        cmd.extend(["--model", args.model])
    if args.reasoning_effort:
        cmd.extend(["--reasoning-effort", args.reasoning_effort])
    if args.engineering_policy:
        cmd.extend(["--engineering-policy", args.engineering_policy])
    if args.no_goal_continuation:
        cmd.append("--no-goal-continuation")
    return cmd


def main() -> int:
    parser = argparse.ArgumentParser(description="Harbor ACP stdio driver for aster-acp")
    parser.add_argument("--binary", required=True)
    parser.add_argument("--config", required=True)
    parser.add_argument("--cwd", required=True)
    parser.add_argument("--prompt-file", required=True)
    parser.add_argument("--result-file", required=True)
    parser.add_argument("--logs-dir", default="/logs/agent")
    parser.add_argument("--model", default="")
    parser.add_argument("--reasoning-effort", default="")
    parser.add_argument("--engineering-policy", default="")
    parser.add_argument("--no-goal-continuation", action="store_true")
    parser.add_argument("--max-execution-ms", type=int, default=28_800_000)
    parser.add_argument("--timeout", type=int, default=29_100)
    args = parser.parse_args()

    prompt_text = Path(args.prompt_file).read_text(encoding="utf-8")
    logs_dir = Path(args.logs_dir)
    logs_dir.mkdir(parents=True, exist_ok=True)
    events_path = logs_dir / "acp-events.jsonl"
    stderr_path = logs_dir / "aster-acp.stderr.log"

    cmd = _build_argv(args)
    print(f"[acp-driver] launch: {' '.join(cmd)}", flush=True)

    stderr_file = stderr_path.open("w", encoding="utf-8")
    events_file = events_path.open("w", encoding="utf-8")
    events_lock = threading.Lock()

    proc = subprocess.Popen(
        cmd,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=stderr_file,
        text=True,
        bufsize=1,
    )

    started = time.time()
    next_id = iter(range(1, 100_000))
    pending: dict[int, Any] = {}
    pending_lock = threading.Lock()
    state: dict[str, Any] = {
        "session": None,
        "tools": 0,
        "text": [],
        "stop": None,
        "host_gate_binds": 0,
        "gate_continuations": 0,
    }

    def record_event(event_type: str, payload: Any) -> None:
        with events_lock:
            events_file.write(
                json.dumps(
                    {
                        "ts": round(time.time(), 3),
                        "event_type": event_type,
                        "payload": payload,
                    },
                    ensure_ascii=False,
                )
                + "\n"
            )
            events_file.flush()

    def reader() -> None:
        assert proc.stdout is not None
        for raw_line in proc.stdout:
            line = raw_line.strip()
            if not line:
                continue
            try:
                message = json.loads(line)
            except json.JSONDecodeError:
                print(f"[acp-raw] {line[:200]}", flush=True)
                continue

            msg_id = message.get("id")
            if msg_id is not None and "method" not in message:
                with pending_lock:
                    callback = pending.pop(msg_id, None)
                if callback is not None:
                    callback(message)
                continue

            method = message.get("method")
            params = message.get("params") or {}
            if method == "session/update":
                record_event("session_update", params)
                update = params.get("update") or {}
                kind = update.get("sessionUpdate")
                if kind == "tool_call":
                    state["tools"] += 1
                    title = update.get("title") or update.get("toolCallId")
                    print(f"[tool #{state['tools']}] {title}", flush=True)
                elif kind == "agent_message_chunk":
                    chunk = update.get("content") or {}
                    if chunk.get("type") == "text":
                        state["text"].append(chunk.get("text", ""))
                elif kind == "host_gate_bound":
                    state["host_gate_binds"] += 1
                    print(
                        f"[host_gate_bound #{state['host_gate_binds']}] {update.get('effect_digest')}",
                        flush=True,
                    )
                elif kind == "completion_gate_continued":
                    state["gate_continuations"] += 1
                    print(
                        f"[completion_gate_continued #{state['gate_continuations']}]",
                        flush=True,
                    )
            elif method == "session/request_permission" and msg_id is not None:
                record_event("request_permission", params)
                _send(
                    proc,
                    {
                        "jsonrpc": "2.0",
                        "id": msg_id,
                        "result": {"outcome": _select_allow_option(params)},
                    },
                )
            elif method and msg_id is not None:
                record_event("client_request", {"method": method, "params": params})
                _send(
                    proc,
                    {
                        "jsonrpc": "2.0",
                        "id": msg_id,
                        "error": {"code": -32601, "message": f"unsupported method: {method}"},
                    },
                )
            elif method:
                record_event("ext_notification", {"method": method, "params": params})
                update = params.get("update") if isinstance(params, dict) else None
                if isinstance(update, dict):
                    kind = update.get("sessionUpdate")
                    if kind == "host_gate_bound":
                        state["host_gate_binds"] += 1
                        print(
                            f"[host_gate_bound #{state['host_gate_binds']}] {update.get('effect_digest')}",
                            flush=True,
                        )
                    elif kind == "completion_gate_continued":
                        state["gate_continuations"] += 1
                        print(
                            f"[completion_gate_continued #{state['gate_continuations']}]",
                            flush=True,
                        )

        # Wake any waiting request if the agent exited early.
        with pending_lock:
            waiting = list(pending.values())
            pending.clear()
        for callback in waiting:
            callback({"error": {"code": -32000, "message": "aster-acp stdout closed early"}})

    thread = threading.Thread(target=reader, daemon=True)
    thread.start()

    def request(method: str, params: dict[str, Any], timeout: float = 120.0) -> Any:
        ident = next(next_id)
        done = threading.Event()
        box: dict[str, Any] = {}

        def resolve(message: dict[str, Any]) -> None:
            box["message"] = message
            done.set()

        with pending_lock:
            pending[ident] = resolve
        _send(proc, {"jsonrpc": "2.0", "id": ident, "method": method, "params": params})
        if not done.wait(timeout):
            with pending_lock:
                pending.pop(ident, None)
            raise TimeoutError(f"ACP request timed out after {timeout:.0f}s: {method}")
        msg = box["message"]
        if "error" in msg:
            raise RuntimeError(f"{method}: {msg['error']}")
        return msg.get("result")

    prompt_error: Exception | None = None
    try:
        init = request("initialize", {"protocolVersion": 1, "clientCapabilities": {}}, timeout=60.0)
        record_event("initialize", init)
        print(f"[init] {json.dumps((init or {}).get('agentInfo'), ensure_ascii=False)}", flush=True)

        session = request(
            "session/new",
            {
                "cwd": args.cwd,
                "mcpServers": [],
                "_meta": {"asterHost": {"completionAttestation": "disk_content"}},
            },
            timeout=60.0,
        )
        record_event("session_new", session)
        session_id = (session or {}).get("sessionId")
        if not session_id:
            raise RuntimeError(f"session/new returned no sessionId: {session}")
        state["session"] = session_id
        print(f"[session] {session_id}", flush=True)

        result = request(
            "session/prompt",
            {
                "sessionId": session_id,
                "prompt": [{"type": "text", "text": prompt_text}],
            },
            timeout=float(args.timeout),
        )
        record_event("prompt_response", result)
        state["stop"] = (result or {}).get("stopReason")
    except Exception as error:  # noqa: BLE001
        prompt_error = error
        record_event("driver_error", {"error": str(error)})
        print(f"[error] {error}", flush=True)
    finally:
        elapsed = time.time() - started
        if proc.stdin is not None:
            try:
                proc.stdin.close()
            except OSError:
                pass
        try:
            proc.wait(timeout=15)
        except subprocess.TimeoutExpired:
            proc.terminate()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
        thread.join(timeout=5)
        events_file.close()
        stderr_file.close()
        print(
            f"[acp-driver] done tools={state['tools']} stop={state['stop']} "
            f"host_binds={state['host_gate_binds']} gate_cont={state['gate_continuations']} "
            f"elapsed={elapsed:.1f}s",
            flush=True,
        )

    result_path = Path(args.result_file)
    if result_path.is_file():
        try:
            record = json.loads(result_path.read_text(encoding="utf-8"))
            if record.get("schema") == TERMINAL_BENCH_RESULT_SCHEMA:
                print(
                    "[result]",
                    json.dumps(
                        {
                            k: record.get(k)
                            for k in (
                                "outcome",
                                "reason",
                                "terminalEvent",
                                "exitCode",
                                "durationMs",
                                "turns",
                                "toolCalls",
                                "successfulToolCalls",
                                "hostGateBindCount",
                                "gateContinuationCount",
                                "errorCount",
                            )
                        },
                        ensure_ascii=False,
                    ),
                    flush=True,
                )
                return 0 if record.get("outcome") == "succeeded" else 1
        except (OSError, json.JSONDecodeError) as exc:
            print(f"[error] failed reading result file {result_path}: {exc}", flush=True)

    if prompt_error is not None:
        return 1
    return 0 if state["stop"] in ("end_turn", "max_tokens", "max_turn_requests") else 1


if __name__ == "__main__":
    sys.exit(main())
