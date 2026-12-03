"""Exercise recovery using a paired CLI/ACP build and disposable loopback fixtures."""

import argparse
import asyncio
import base64
import contextlib
import errno
import fcntl
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import pty
import select
import shlex
import signal
import struct
import subprocess
import tempfile
import termios
import threading
import time


def facts_at(path):
    return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]


class Fixture:
    def __init__(self, root, cli, acp, mode):
        self.root = root.resolve()
        self.cli, self.acp, self.mode = cli, acp, mode
        self.home = self.root / "home"
        self.home.mkdir()
        self.workspace = self.root / "workspace"
        self.workspace.mkdir()
        (self.workspace / "source.txt").write_bytes(b"input")
        self.calls = []
        self.child_log = None
        self.removed_receipt = None
        self.holding = threading.Event()
        self.finished = threading.Event()
        self.handlers = []
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), self.handler())
        self.thread = threading.Thread(target=self.server.serve_forever)
        self.config = self.root / "fixture.acl"
        self.config.write_text(
            'default_model = "mock/gpt"\n'
            'providers "mock" {\n'
            '  api_key = "fixture"\n'
            f'  base_url = "http://127.0.0.1:{self.server.server_port}/v1"\n'
            '  models "gpt" { }\n'
            '}\n',
            encoding="utf-8",
        )
        self.env = {
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin",
            "HOME": str(self.home),
            "ASTER_HOME": str(self.home / ".aster"),
            "GROK_HOME": str(self.home / "grok"),
            "ASTER_CONFIG": str(self.config),
            "ASTER_ACP_AGENT_BIN": str(self.acp),
            "ASTER_DISABLE_CURSOR_ACCOUNT": "1",
            "ASTER_DISABLE_GROK_ACCOUNT": "1",
            "TERM": "dumb",
            "LANG": "en_US.UTF-8",
        }
        self.thread.start()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.finished.set()
        self.server.shutdown()
        self.thread.join()
        self.server.server_close()

    def remove_terminal_receipt(self):
        # This simulates loss of the genuine child tail after its write. The
        # relay observes the next provider request, after the original receipt,
        # and no response is sent until the parent has handled the deadline.
        (self.child_log,) = self.workspace.glob(".aster/child-runs/*/*.jsonl")
        rows = facts_at(self.child_log)
        prepared = next(row for row in rows if row["type"] == "tool.prepared")
        self.removed_receipt = next(row for row in rows if row["type"] == "tool.result")
        assert self.removed_receipt["payload"]["receipt"]["effects"]["completeness"] == "complete"
        assert (self.workspace / "child-effect.txt").read_bytes() == b"branch-only"
        original_lines = self.child_log.read_bytes().splitlines(keepends=True)
        with self.child_log.open("r+b") as f:
            f.truncate(sum(map(len, original_lines[:prepared["seq"]])))

    def handler(self):
        fixture = self

        class Provider(BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_body("application/json", json.dumps({"data": [{"id": "gpt"}]}))

            def do_POST(self):
                try:
                    payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                    reply = fixture.reply(payload)
                    self.respond(payload, reply)
                except (BrokenPipeError, ConnectionResetError):
                    pass
                except Exception as error:
                    fixture.handlers.append(repr(error))
                    self.send_error(500)

            def respond(self, payload, reply):
                call = isinstance(reply, tuple)
                msg = {"role": "assistant", "content": None if call else reply}
                if call:
                    name, arguments, call_id = reply
                    msg["tool_calls"] = [{
                        "index": 0, "type": "function", "id": call_id,
                        "function": {"name": name, "arguments": json.dumps(arguments)},
                    }]
                finish = "tool_calls" if call else "stop"
                usage = {"prompt_tokens": 13, "completion_tokens": 5, "total_tokens": 18}
                if payload.get("stream"):
                    chunks = [
                        {"choices": [{"index": 0, "delta": msg}]},
                        {"choices": [{"index": 0, "delta": {}, "finish_reason": finish}], "usage": usage},
                    ]
                    frames = "".join("data: " + json.dumps(chunk) + "\n\n" for chunk in chunks)
                    self.send_body("text/event-stream", frames + "data: [DONE]\n\n")
                else:
                    self.send_body("application/json", json.dumps({
                        "id": "fixture", "object": "chat.completion", "usage": usage,
                        "choices": [{"index": 0, "message": msg, "finish_reason": finish}],
                    }))

            def send_body(self, content_type, text):
                data = text.encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", content_type)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def log_message(self, *_):
                pass

        return Provider

    def reply(self, payload):
        messages = payload["messages"]
        system = str(messages[0]["content"])
        users = "\n".join(str(m.get("content")) for m in messages if m["role"] == "user")
        if "generating the session title" in system:
            return "Inspect local source file"
        if "extract durable, reusable memory" in system:
            return '{"items":[]}'
        if "pre-analysis assistant" in system:
            return json.dumps({
                "intent": "GeneralPurpose", "requires_planning": False,
                "goal": {"description": "Complete task", "success_criteria": []},
                "execution_plan": {"complexity": "Simple", "steps": [], "required_tools": []},
                "optimized_input": "",
            })
        if "CHILD_VERIFY_FIXTURE" in users:
            self.calls.append("child")
            if self.calls.count("child") == 1:
                if self.mode in ("known-effects", "unknown", "goal-timeout-known", "goal-timeout-unknown", "reconnect-unknown"):
                    return "bash", {"command": "printf branch-only > child-effect.txt"}, "child-bash"
                return "read", {"file_path": "source.txt"}, "child-read"
            if self.mode in ("unknown", "goal-timeout-unknown", "reconnect-unknown"):
                self.remove_terminal_receipt()
            self.holding.set()
            self.finished.wait(15)
            return "Inspected."
        goal_timeout = self.mode.startswith("goal-timeout-") and "Execute only the current admitted step" in users
        if "PARENT_VERIFY_FIXTURE" in users or goal_timeout:
            self.calls.append("parent")
            step = self.calls.count("parent")
            if step == 1:
                return "task", {
                    "tasks": [{
                        "agent": "verification", "description": "验证本地输入",
                        "prompt": "CHILD_VERIFY_FIXTURE read source.txt then summarize.",
                    }],
                    "timeout_ms": 2000,
                }, "verification-task"
            if step == 2:
                if goal_timeout:
                    # Measuring the resulting bytes catches a duplicate
                    # execution, even if it reused the original invocation ID.
                    return "bash", {"command": "printf continued >> next.txt"}, "next-write"
                return "write", {"file_path": "next.txt", "content": "continued"}, "next-write"
            return "Finished."
        if "COLD_GOAL_FIXTURE" in system or "COLD_GOAL_FIXTURE" in users:
            self.calls.append("goal")
            self.holding.set()
            self.finished.wait(25)
            return "Goal fixture released."
        self.calls.append("ordinary")
        return "Fixture reply."

    def log(self, session=None):
        paths = [p for p in self.workspace.rglob("*.jsonl") if "child-runs" not in p.parts]
        if session is not None:
            paths = [p for p in paths if p.stem == session]
        (path,) = paths
        return path


class Wire:
    def __init__(self, fixture, label):
        self.fixture = fixture
        self.label = label
        self.packets = []
        self.seq = 0

    async def __aenter__(self):
        self.stderr = (self.fixture.root / (self.label + ".stderr")).open("wb")
        self.proc = await asyncio.create_subprocess_exec(
            str(self.fixture.acp), "--config", str(self.fixture.config),
            "--cwd", str(self.fixture.workspace),
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
            stderr=self.stderr, env=self.fixture.env,
        )
        await self.require("initialize", protocolVersion=1, clientCapabilities={})
        return self

    async def __aexit__(self, *_):
        self.proc.stdin.close()
        try:
            await asyncio.wait_for(self.proc.wait(), 2)
        except asyncio.TimeoutError:
            self.proc.kill()
            await asyncio.wait_for(self.proc.wait(), 5)
        self.stderr.close()

    async def send(self, method, params, request=True):
        message = {"jsonrpc": "2.0", "method": method, "params": params}
        if request:
            self.seq += 1
            message["id"] = self.seq
        self.proc.stdin.write((json.dumps(message) + "\n").encode("utf-8"))
        await self.proc.stdin.drain()
        return message.get("id")

    async def receive(self, request_id):
        first_packet = len(self.packets)
        deadline = time.monotonic() + 25
        while line := await asyncio.wait_for(self.proc.stdout.readline(), deadline - time.monotonic()):
            msg = json.loads(line)
            self.packets.append(msg)
            if msg.get("method") == "session/request_permission":
                option = msg["params"]["options"][0]["optionId"]
                reply = {"jsonrpc": "2.0", "id": msg["id"], "result": {
                    "outcome": {"outcome": "selected", "optionId": option},
                }}
                self.proc.stdin.write((json.dumps(reply) + "\n").encode("utf-8"))
                await self.proc.stdin.drain()
            elif msg.get("id") == request_id:
                return msg, self.packets[first_packet:-1]
        raise AssertionError(f"ACP EOF waiting on {request_id}")

    async def call(self, method, **params):
        return await self.receive(await self.send(method, params))

    async def require(self, method, **params):
        msg, notes = await self.call(method, **params)
        assert "result" in msg, msg
        return msg["result"], notes

    async def create(self, policy=True):
        params = {"cwd": str(self.fixture.workspace), "mcpServers": []}
        if not policy:
            params["_meta"] = {"asterEngineering": {"policy": "none"}}
        return (await self.require("session/new", **params))[0]["sessionId"]

    async def load(self, session):
        return await self.require(
            "session/load", sessionId=session, cwd=str(self.fixture.workspace), mcpServers=[],
        )

    async def prompt(self, session, text):
        return await self.call("session/prompt", sessionId=session,
                               prompt=[{"type": "text", "text": text}])

    async def goal_state(self, session):
        return (await self.require("_aster/goal/state", session_id=session))[0]

    async def accept_goal(self, session, name):
        current = await self.goal_state(session)
        base = {
            "session_id": session, "goal_id": "fixture-goal",
            "workspace": {"id": str(self.fixture.workspace), "display_root": str(self.fixture.workspace)},
            "work_policy_digest": current["work_policy_digest"],
        }
        created, _ = await self.require(
            "_aster/goal/definition", **base, kind="create", operation_id="create",
            goal={"description": name, "success_criteria": ["Verified"], "progress": 0.0,
                  "achieved": False, "created_at": 1, "achieved_at": None},
            non_goals=[], scope_fact_sequences=[], expected_goal_revision=None,
            expected_plan_revision=None, expected_goal_sequence=None,
        )
        proposed, _ = await self.require(
            "_aster/goal/plan", **goal_command(created, "propose_plan"),
            plan={"goal": name, "complexity": "Simple", "required_tools": [], "estimated_steps": 1,
                  "steps": [{"id": "verify", "content": "复核冷恢复 Verify release", "status": "pending",
                             "priority": "medium", "success_criteria": "Verified"}]},
            proposal_sequence=None,
        )
        accepted, _ = await self.require(
            "_aster/goal/plan", **goal_command(proposed, "accept_plan"),
            plan=None, proposal_sequence=proposed["plan_fact_sequence"],
        )
        assert accepted["plan_accepted"]
        return accepted


def goal_command(ref, kind):
    return {
        **{k: ref["binding"][k] for k in ("session_id", "goal_id", "workspace", "work_policy_digest")},
        "kind": kind, "operation_id": kind,
        "expected_goal_revision": ref["binding"]["goal_revision"],
        "expected_plan_revision": ref["plan_revision"], "expected_goal_sequence": ref["goal_sequence"],
    }


def plans(notes):
    return [
        {"origin": p.get("_meta", {}).get("origin"),
         "entries": [[e["_meta"]["id"], e["_meta"].get("asterStatus", e["status"])]
                     for e in p["update"]["entries"]]}
        for n in notes if n.get("method") == "session/update"
        if (p := n["params"])["update"]["sessionUpdate"] == "plan"
    ]


def notes_text(notes):
    return "".join(
        content.get("text", "")
        for n in notes if n.get("method") == "session/update"
        if isinstance(content := n["params"]["update"].get("content"), dict)
    )


def receipt_summary(rows):
    calls = {
        call["id"]: call["name"]
        for row in rows if row["type"] == "model.turn"
        if (call := row["payload"].get("call"))
    }
    result = []
    for row in rows:
        if receipt := row["payload"].get("receipt"):
            effects = receipt["effects"]
            output = receipt.get("output", "")
            data = json.loads(output) if output.startswith('{"kind":"aster.fact_tool_result"') else {}
            call_id = receipt["identity"]["tool_call_id"]
            result.append({
                "seq": row["seq"], "id": call_id, "tool": calls.get(call_id),
                "outcome": receipt["outcome"], "completeness": effects["completeness"],
                "unresolved": effects.get("unresolved_external_operations", []),
                "changes": [change["path"] for change in effects.get("changes", [])],
                "output": data.get("text", output),
                "duration_ms": (data.get("metadata") or {}).get("duration_ms"),
            })
    return result


async def timeout_case(fixture):
    result = await asyncio.to_thread(
        subprocess.run,
        [str(fixture.cli), "--no-plan", "--model", "mock/gpt", "--allow", "*",
         "--permission-mode", "acceptEdits", "-p",
         "PARENT_VERIFY_FIXTURE inspect via verification child then write the next file."],
        cwd=fixture.workspace, env=fixture.env, capture_output=True, text=True, timeout=35,
    )
    assert not fixture.handlers, fixture.handlers
    path = fixture.log()
    rows = facts_at(path)
    receipts = receipt_summary(rows)
    children = [
        receipt_summary(facts_at(child))
        for child in fixture.workspace.glob(".aster/child-runs/*/*.jsonl")
    ]
    next_path = fixture.workspace / "next.txt"
    report = {
        "exit": result.returncode, "model_requests": fixture.calls.copy(),
        "stdout": result.stdout, "stderr": result.stderr,
        "next_file": next_path.read_text(encoding="utf-8") if next_path.exists() else None,
        "turn_complete": any(row["type"] == "turn.complete" for row in rows),
        "parent_receipts": receipts, "child_receipts": children,
    }
    report_file = fixture.root / "timeout.json"
    report_file.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    assert fixture.holding.is_set(), report
    parent, next_write = receipts
    assert parent["tool"] == "task" and parent["seq"] < next_write["seq"], report
    assert "timed out after 2000 ms" in parent["output"], report
    assert next_write["tool"] == "write", report
    if fixture.mode in ("known", "known-effects"):
        assert parent["completeness"] == "complete" and not parent["unresolved"], report
        assert next_write["outcome"] == "succeeded" and next_write["changes"] == ["next.txt"], report
        assert fixture.calls.count("parent") == 3 and fixture.calls.count("child") == 2, report
        assert report["next_file"] == "continued" and result.returncode == 0, report
        assert report["turn_complete"] is True, report
        assert len(children) == 1 and len(children[0]) == 1, report
        assert children[0][0]["outcome"] == "succeeded", report
        if fixture.mode == "known-effects":
            assert children[0][0]["tool"] == "bash" and children[0][0]["changes"] == ["child-effect.txt"]
            assert parent["changes"] == ["child-effect.txt"], report
            report["child_effect_bytes"] = (fixture.workspace / "child-effect.txt").read_text(encoding="utf-8")
            assert report["child_effect_bytes"] == "branch-only", report
        else:
            assert children[0][0]["tool"] == "read" and not children[0][0]["changes"], report
    else:
        assert fixture.removed_receipt is not None, report
        assert parent["completeness"] == "incomplete" and parent["unresolved"], report
        assert next_write["outcome"] == "denied", report
        assert "tool_effect_unresolved" in next_write["output"], report
        assert not next_path.exists() and not report["turn_complete"] and result.returncode != 0, report
        before = path.read_bytes()
        count = fixture.calls.count("parent") + fixture.calls.count("child")
        async with Wire(fixture, "reopen-unknown") as wire:
            loaded, notes = await wire.load(path.stem)
            meta = loaded["_meta"]
            assert meta["interruptedTurnUnresolvedTool"] is True, meta
            assert not meta["interruptedTurnResumable"] and not meta["activeGoalResumable"], meta
            assert path.read_bytes().startswith(before), "cold load must preserve prior fact bytes"
            assert fixture.calls.count("parent") + fixture.calls.count("child") == count
            report["reopened"] = {"flags": meta, "plan": plans(notes), "prefix_preserved": True}
            report["post_crash_child_bytes"] = (fixture.workspace / "child-effect.txt").read_text(
                encoding="utf-8"
            )
            await wire.accept_goal(path.stem, "COLD_GOAL_FIXTURE 原生恢复复核")
            assert (await wire.goal_state(path.stem))["tick"] == "reconcile"

        async with Wire(fixture, "reopen-unknown-goal") as wire:
            loaded, notes = await wire.load(path.stem)
            meta = loaded["_meta"]
            assert meta["interruptedTurnUnresolvedTool"] and not meta["activeGoalResumable"], meta
            assert plans(notes) == [{"origin": "core.goal_plan", "entries": [["verify", "pending"]]}], notes
            reply, status_notes = await wire.prompt(path.stem, "/goal status")
            assert "result" in reply and "核对执行记录" in notes_text(status_notes), (reply, status_notes)
            assert path.read_bytes().startswith(before)
            assert fixture.calls.count("parent") + fixture.calls.count("child") == count
            report["reopened_with_goal"] = {
                "flags": meta, "plan": plans(notes), "status": notes_text(status_notes), "prefix_preserved": True,
            }
    report_file.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return report


async def goal_timeout_case(fixture):
    async with Wire(fixture, "goal-timeout") as wire:
        session = await wire.create()
        await wire.accept_goal(session, "GOAL_TIMEOUT_FIXTURE 复核子任务超时后的续写")
        reply, notes = await wire.prompt(session, "/goal resume")
        state = await wire.goal_state(session)
    rows = facts_at(fixture.log(session))
    receipts = receipt_summary(rows)
    assert not fixture.handlers, fixture.handlers
    assert fixture.holding.is_set() and fixture.calls == ["parent", "child", "child", "parent", "parent"], fixture.calls
    assert any(row["type"] == "aster.goal.slice.admitted" for row in rows)
    status = [line for line in notes_text(notes).strip().splitlines() if line.strip()]
    assert len(receipts) == 2, receipts
    parent, write = receipts
    assert parent["tool"] == "task" and write["tool"] == "bash" and parent["seq"] < write["seq"], receipts
    assert "timed out after 2000 ms" in parent["output"], parent
    assert parent["outcome"] == "failed", parent
    target = fixture.workspace / "next.txt"
    report = {
        "session": session, "reply": reply, "status": status, "plan": plans(notes),
        "next_action": "printf continued >> next.txt",
        "model_requests": fixture.calls, "goal_tick": state["tick"],
        "goal_state": state["definition"]["state"], "parent_receipts": receipts,
        "nonempty_goal_settlements": [row["payload"]["body"]["outcome"] for row in rows
                                      if row["type"] == "aster.goal.slice.settled"],
    }
    if fixture.mode == "goal-timeout-known":
        assert parent["completeness"] == "complete" and parent["changes"] == ["child-effect.txt"], report
        assert write["outcome"] == "succeeded" and write["changes"] == ["next.txt"], report
        assert target.read_bytes() == b"continued", report
        assert reply["error"]["data"]["kind"] == "completion_gate", report
        assert report["goal_state"] == "active" and report["nonempty_goal_settlements"] == ["interrupted"], report
    else:
        assert fixture.removed_receipt is not None, report
        assert parent["completeness"] == "incomplete" and parent["unresolved"], report
        assert write["outcome"] == "denied" and not target.exists(), report
        assert report["goal_tick"] == "reconcile" and report["goal_state"] == "active", report
        assert report["nonempty_goal_settlements"] == [], report
        error = reply["error"]["data"]
        assert error["kind"] == "tool_effect_unresolved" and error["recovery"]["sameSession"], report
        assert not error["recovery"]["automaticRecovery"] and any("核对执行记录" in line for line in status), report
        report["removed_child_receipt_seq"] = fixture.removed_receipt["seq"]
        async with Wire(fixture, "goal-timeout-unknown-reopen") as wire:
            loaded, notes = await wire.load(session)
            assert loaded["_meta"]["interruptedTurnUnresolvedTool"] and not loaded["_meta"]["activeGoalResumable"], loaded
            assert plans(notes) == [{"origin": "core.goal_plan", "entries": [["verify", "pending"]]}], notes
            report["reopened"] = {"flags": loaded["_meta"], "plan": plans(notes)}
    report["next_file"] = target.read_text(encoding="utf-8") if target.exists() else None
    report["child_effect_bytes"] = (fixture.workspace / "child-effect.txt").read_text(encoding="utf-8")
    assert report["child_effect_bytes"] == "branch-only", report
    return report


def corrupt_model_fact(fixture, session):
    path = fixture.log(session)
    lines = path.read_bytes().splitlines(keepends=True)
    for index, line in enumerate(lines):
        row = json.loads(line)
        if row["type"] == "model.turn" and row["payload"]["kind"] == "text":
            assert isinstance(row["payload"]["text"], str), row
            row["payload"]["text"] = 17
            lines[index] = (json.dumps(row) + "\n").encode("utf-8")
            path.write_bytes(b"".join(lines))
            return
    raise AssertionError("fixture did not persist a model text decision")


async def goal_case(fixture):
    corrupt = fixture.mode in ("corrupt", "seed-corrupt")
    has_pager_metadata = corrupt or fixture.mode.startswith("reconnect-")
    if has_pager_metadata:
        # Seed through the CLI so a normal --resume has real Pager metadata.
        started = await asyncio.to_thread(
            subprocess.run,
            [str(fixture.cli), "--no-plan", "--model", "mock/gpt", "-p", "Seed native recovery fixture."],
            cwd=fixture.workspace, env=fixture.env, capture_output=True, text=True, timeout=20,
        )
        assert started.returncode == 0, started
        session = fixture.log().stem
    async with Wire(fixture, "setup") as wire:
        if has_pager_metadata:
            await wire.load(session)
        else:
            session = await wire.create()
        await wire.accept_goal(session, "COLD_GOAL_FIXTURE 原生恢复复核")
        preview = (await wire.goal_state(session))["tick"]
    assert preview == "advance", preview
    # A stale ordinary checklist makes origin selection observable.
    name = "id_" + base64.urlsafe_b64encode(session.encode()).decode().rstrip("=") + ".json"
    checkpoint = next(fixture.root.rglob(name))
    value = json.loads(checkpoint.read_text(encoding="utf-8"))
    value["session"]["tasks"] = [
        {"id": "ordinary", "content": "Ordinary checklist", "status": "in_progress",
         "priority": "medium", "dependencies": []},
    ]
    checkpoint.write_text(json.dumps(value), encoding="utf-8")
    if corrupt:
        corrupt_model_fact(fixture, session)
    if fixture.mode in ("seed", "seed-corrupt") or fixture.mode.startswith("reconnect-"):
        return {"session": session, "workspace": str(fixture.workspace), "env": fixture.env}

    report = {"session": session, "typed_create_preview": preview}
    path = fixture.log(session)
    if fixture.mode == "corrupt":
        before = path.read_bytes()
        before_requests = len(fixture.calls)
        async with Wire(fixture, "corrupt-load") as wire:
            packet, notes = await wire.call(
                "session/load", sessionId=session, cwd=str(fixture.workspace), mcpServers=[],
            )
            report["cold_load"] = packet
            report["plan"] = plans(notes)
            report["model_requests"] = len(fixture.calls) - before_requests
            report["prior_fact_bytes_preserved"] = path.read_bytes() == before
            assert "error" in packet or not packet["result"]["_meta"]["activeGoalResumable"], report
            assert not report["plan"] and report["model_requests"] == 0, report
            assert report["prior_fact_bytes_preserved"], report
        return report

    async with Wire(fixture, "first-load") as wire:
        loaded, notes = await wire.load(session)
        report["cold_load"] = {"flags": loaded["_meta"], "plan": plans(notes)}
        assert plans(notes) == [{"origin": "core.goal_plan", "entries": [["verify", "pending"]]}], notes
        assert loaded["_meta"]["activeGoalResumable"], loaded
        start_id = await wire.send("session/prompt", {
            "sessionId": session, "prompt": [{"type": "text", "text": "/goal resume"}],
        })
        assert await asyncio.to_thread(fixture.holding.wait, 10), fixture.calls
        assert any(row["type"] == "aster.goal.slice.admitted" for row in facts_at(path))
        wire.proc.kill()
        await asyncio.wait_for(wire.proc.wait(), 5)
        report["first_active_prompt"] = {"request": start_id, "model_seen": True, "process_killed": True}

    before = path.read_bytes()
    assert not any(row["type"] == "aster.goal.slice.settled" for row in facts_at(path))
    requests_before_load = fixture.calls.count("goal")
    async with Wire(fixture, "reconcile-load") as wire:
        loaded, notes = await wire.load(session)
        assert plans(notes) == [{"origin": "core.goal_plan", "entries": [["verify", "pending"]]}], notes
        state = await wire.goal_state(session)
        status, status_notes = await wire.prompt(session, "/goal status")
        assert "result" in status and state["tick"] == "reconcile", (status, state)
        text = notes_text(status_notes)
        assert "核对执行记录" in text or "reconcile" in text.lower(), status_notes
        assert fixture.calls.count("goal") == requests_before_load and path.read_bytes().startswith(before)
        report["orphan_load"] = {"flags": loaded["_meta"], "plan": plans(notes), "tick": state["tick"],
                                 "status": text, "prior_fact_bytes_preserved": True}
        fixture.holding.clear()
        prompt_id = await wire.send("session/prompt", {
            "sessionId": session, "prompt": [{"type": "text", "text": "/goal resume"}],
        })
        assert await asyncio.to_thread(fixture.holding.wait, 10), fixture.calls
        settled = [row for row in facts_at(path) if row["type"] == "aster.goal.slice.settled"]
        assert len(settled) == 1 and settled[0]["payload"]["body"]["outcome"] == "interrupted", settled
        await wire.send("session/cancel", {"sessionId": session}, request=False)
        reply, _ = await wire.receive(prompt_id)
        assert reply["result"]["stopReason"] == "cancelled", reply
        cancelled, notes = await wire.require("_aster/goal/control", **goal_command(
            (await wire.goal_state(session))["definition"], "cancel",
        ))
        assert cancelled["state"] == "cancelled", cancelled
        report["cancelled"] = {"prompt_result": reply["result"], "durable_state": cancelled["state"],
                               "retained_settlement": settled[0]["payload"]["body"]["outcome"],
                               "plan": plans(notes)}

    async with Wire(fixture, "after-cancel") as wire:
        loaded, notes = await wire.load(session)
        state = await wire.goal_state(session)
        assert state["definition"]["state"] == "cancelled" and state["tick"] is None, state
        assert not loaded["_meta"]["activeGoalResumable"], loaded
        assert plans(notes) == [{"origin": "core.plan_projection", "entries": [["ordinary", "in_progress"]]}], notes
        _, status_notes = await wire.prompt(session, "/goal status")
        report["reopened_cancelled"] = {"flags": loaded["_meta"], "plan": plans(notes),
                                        "status": notes_text(status_notes)}
    return report


def native_cold_render(fixture, session, decoder, expect_corrupt_reason):
    cols, rows = 96, 28
    env = {**fixture.env, "TERM": "xterm-256color", "TERM_PROGRAM": "Apple_Terminal", "COLORTERM": "truecolor"}
    reconnect = fixture.mode.startswith("reconnect-")
    if reconnect:
        # Record only PIDs of the real sidecars started by this fixture's CLI.
        pid_log = fixture.root / "sidecars"
        launcher = fixture.root / "acp-launcher"
        launcher.write_text(
            "#!/bin/sh\n"
            f"printf '%s\\n' \"$$\" >> {shlex.quote(str(pid_log))}\n"
            f"exec {shlex.quote(str(fixture.acp))} \"$@\"\n",
            encoding="utf-8",
        )
        launcher.chmod(0o700)
        env["ASTER_ACP_AGENT_BIN"] = str(launcher)
    command = [str(fixture.cli), "--model", "mock/gpt", "--fullscreen", "--resume", session]
    capture = fixture.root / "cold.ansi"
    pid, descriptor = pty.fork()
    if pid == 0:
        fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
        os.chdir(fixture.workspace)
        os.execve(command[0], command, env)

    player = subprocess.Popen([str(decoder.resolve())], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    player.stdin.write(f"resize {rows} {cols}\n".encode("utf-8"))
    player.stdin.flush()
    cpr_tail = b""
    alive = True

    def pump(wait, output):
        nonlocal cpr_tail, alive
        deadline = time.monotonic() + wait
        while alive and (remaining := deadline - time.monotonic()) > 0:
            if not select.select([descriptor], [], [], remaining)[0]:
                break
            try:
                frame = os.read(descriptor, 65536)
            except OSError as error:
                if error.errno != errno.EIO:
                    raise
                frame = b""
            if not frame:
                alive = False
                break
            output.write(frame)
            player.stdin.write(f"data {len(frame)}\n".encode("utf-8") + frame)
            player.stdin.flush()
            cpr = cpr_tail + frame
            if b"\x1b[6n" in cpr:
                os.write(descriptor, b"\x1b[12;1R")
            cpr_tail = cpr[-3:]
        player.stdin.write(b"screen\n")
        player.stdin.flush()
        cursor = player.stdout.readline().decode("utf-8").strip()
        screen = "".join(player.stdout.readline().decode("utf-8") for _ in range(rows))
        return f"{cols}x{rows}; cursor {cursor}\n{screen}"

    result = {}
    try:
        with capture.open("wb") as output:
            deadline = time.monotonic() + 25
            trusted = False
            while (remaining := deadline - time.monotonic()) > 0:
                screen = pump(min(0.25, remaining), output)
                if not trusted and "Do you trust the contents" in screen:
                    os.write(descriptor, b"y")
                    trusted = True
                expected = "Turn failed" if fixture.mode == "corrupt" else "复核冷恢复 Verify release"
                if expected in screen or not alive:
                    break
            screen = pump(1, output)
            (fixture.root / "cold-initial.txt").write_text(screen, encoding="utf-8")
            result["initial"] = screen
            if alive and fixture.mode == "unknown":
                assert "复核冷恢复 Verify release" in screen, screen
                result["reason_visible_on_load"] = "核对执行记录" in screen or "unresolved tool boundary" in screen
                os.write(descriptor, b"\x1b[200~/goal status\x1b[201~\r")
                deadline = time.monotonic() + 8
                while (remaining := deadline - time.monotonic()) > 0:
                    screen = pump(min(0.25, remaining), output)
                    if "核对执行记录" in screen or not alive:
                        break
                (fixture.root / "cold-status.txt").write_text(screen, encoding="utf-8")
                result["explicit_status"] = screen
                assert "核对执行记录后继续" in screen, screen
            if alive and reconnect:
                assert "复核冷恢复 Verify release" in screen, screen
                (first_pid,) = pid_log.read_text(encoding="utf-8").splitlines()
                if fixture.mode == "reconnect-corrupt":
                    corrupt_model_fact(fixture, session)
                log = fixture.log(session)
                before = log.read_bytes()
                os.kill(int(first_pid), signal.SIGKILL)
                deadline = time.monotonic() + 15
                while (remaining := deadline - time.monotonic()) > 0:
                    screen = pump(min(0.2, remaining), output)
                    if fixture.mode == "reconnect-corrupt":
                        if "Session fact record is invalid." in screen:
                            break
                        if not expect_corrupt_reason and "Session restore failed." in screen:
                            break
                    elif fixture.mode == "reconnect-unknown":
                        if "unresolved tool boundary" in screen:
                            break
                    elif fixture.holding.is_set():
                        screen = pump(0.8, output)
                        break
                (fixture.root / "reconnect.txt").write_text(screen, encoding="utf-8")
                result["reconnect"] = screen
                result["first_sidecar"], result["respawned_sidecar"] = pid_log.read_text(encoding="utf-8").splitlines()
                assert result["first_sidecar"] != result["respawned_sidecar"], result
                if fixture.mode == "reconnect-corrupt":
                    assert log.read_bytes() == before
                elif fixture.mode == "reconnect-unknown":
                    assert log.read_bytes().startswith(before)
                    assert "unresolved tool boundary" in screen, screen
                    assert not any(row["type"] == "aster.goal.slice.admitted" for row in facts_at(log))
                else:
                    assert fixture.holding.is_set() and log.read_bytes().startswith(before), result
                    admitted = [row["seq"] for row in facts_at(log) if row["type"] == "aster.goal.slice.admitted"]
                    assert len(admitted) == 1, admitted
                    result["admitted_slice_seq"] = admitted[0]
    finally:
        with contextlib.suppress(ProcessLookupError):
            os.killpg(pid, signal.SIGTERM)
        os.close(descriptor)
        os.waitpid(pid, 0)
        player.stdin.close()
        player.wait(timeout=5)
        player.stdout.close()
    return result


CORRUPT_REASON = "Session fact record is invalid. Automatic recovery stopped."


def has_corrupt_reason(frame):
    text = " ".join(line.strip().lstrip("┃│ ") for line in frame.splitlines())
    return CORRUPT_REASON in text


async def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("bin_dir", type=Path)
    parser.add_argument("case", choices=("known", "known-effects", "unknown", "goal", "corrupt", "seed", "seed-corrupt",
                                         "goal-timeout-known", "goal-timeout-unknown", "reconnect-corrupt", "reconnect-clean", "reconnect-unknown"))
    parser.add_argument("--fixture-dir", type=Path, help="keep the disposable fixture at this new path")
    parser.add_argument("--expect-corrupt-reason", action="store_true")
    parser.add_argument("--pty-decoder", type=Path, help="capture native PTY with the existing vt100 decoder")

    args = parser.parse_args()
    pair = args.bin_dir.resolve()
    if args.case.startswith("reconnect-"):
        assert args.pty_decoder, "--pty-decoder is required for a live reconnect"
    if args.case in ("seed", "seed-corrupt"):
        assert args.fixture_dir, "--fixture-dir is required to retain a fixture for manual PTY"
    with contextlib.ExitStack() as stack:
        if args.fixture_dir:
            root = args.fixture_dir
            root.mkdir()
        else:
            root = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="aster-replay-")))
        fixture = stack.enter_context(Fixture(root, pair / "aster", pair / "aster-acp", args.case))
        if args.case in ("known", "known-effects", "unknown", "reconnect-unknown"):
            report = await timeout_case(fixture)
        elif args.case.startswith("goal-timeout-"):
            report = await goal_timeout_case(fixture)
        else:
            report = await goal_case(fixture)
        if args.pty_decoder:
            before = len(fixture.calls)
            session = report.get("session") or fixture.log().stem
            report["native_pty"] = await asyncio.to_thread(
                native_cold_render, fixture, session, args.pty_decoder, args.expect_corrupt_reason,
            )
            report["pty_added_model_requests"] = len(fixture.calls) - before
            if args.case == "reconnect-corrupt":
                assert report["pty_added_model_requests"] == 0, report
                frame = report["native_pty"]["reconnect"]
                assert "Session restore failed." in frame or "Session fact record is invalid." in frame, frame
            elif args.case == "reconnect-clean":
                assert fixture.calls[before:] == ["goal"], report
            elif args.case == "reconnect-unknown":
                assert report["pty_added_model_requests"] == 0, report
        if args.expect_corrupt_reason and args.case == "reconnect-corrupt":
            assert has_corrupt_reason(report["native_pty"]["reconnect"]), report
        elif args.expect_corrupt_reason:
            assert report["cold_load"]["error"] == {
                "code": -32602, "message": CORRUPT_REASON,
            }, report
            if args.pty_decoder:
                assert has_corrupt_reason(report["native_pty"]["initial"]), report
                assert report["pty_added_model_requests"] == 0, report
        check = [str(fixture.cli), "--build-id"]
        report["cli_build_id"] = subprocess.check_output(check, env=fixture.env, text=True, timeout=10).strip()
        check[0] = str(fixture.acp)
        report["acp_build_id"] = subprocess.check_output(check, env=fixture.env, text=True, timeout=10).strip()
        assert report["cli_build_id"] == report["acp_build_id"], report
        print(json.dumps(report, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    asyncio.run(main())
