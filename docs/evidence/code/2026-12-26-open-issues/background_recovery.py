"""Offline POSIX ACP regressions for background jobs. Requires scripts/kact on PYTHONPATH."""
import argparse
import hashlib
import json
import os
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Thread

from session_contracts import Peer

CASES = (
    "normal", "read_only", "close", "timeout", "cancel", "failed", "failed_tail", "cut",
    "check_after", "foreground_stop", "verify", "strict_verify", "verify_check_after",
    "strict_check_after", "verify_no_write", "strict_verify_no_write", "transient", "fifo",
    "verify_fifo", "strict_verify_fifo", "budget", "count_budget",
)
GAPS = {"fifo", "verify_fifo", "budget", "count_budget"}
CHECKED = {"check_after", "verify_check_after", "verify_no_write", "foreground_stop"}


def shell(command):
    return "bash", {"command": command}


def job(action, **options):
    return "background", dict(action=action, name="writer", **options)


def plan(root, case):
    command = "printf late >> late.txt"
    check = "test -s late.txt"
    if case in ("cancel", "close", "timeout", "foreground_stop"):
        command += "; sleep 5"
    elif case in ("transient", "fifo", "verify_fifo"):
        command += "; mkfifo transient.pipe"
    elif case in ("failed", "failed_tail"):
        command += "; exit 17"
    elif case in ("read_only", "verify_no_write"):
        command = "printf ok" if case == "read_only" else "test -s proof.txt"
        check = "printf ok"
    elif case in ("budget", "count_budget"):
        count = 1400 if case == "budget" else 4300
        prefix = "/".join(["p" * 180] * 3) + "/" if case == "budget" else ""
        (root / "workspace" / prefix).mkdir(parents=True)
        (root / "workspace/build.sh").write_text(
            f"i=0; while [ $i -lt {count} ]; do : > {prefix}b$i; i=$((i+1)); done; {command}")
        command = "sh build.sh"
    calls = []
    if case.startswith("verify"):
        calls += [("write", dict(file_path="proof.txt", content="original")), shell("test -s proof.txt")]
        if case != "verify_no_write":
            check = "test -s proof.txt && " + check
    calls.append(job("start", command=command, execution_timeout_ms=1000 if case == "timeout" else 30000))
    if case == "foreground_stop":
        calls += [shell(check), job("tail", wait_for="until-exit", timeout_ms=80), job("stop"), shell(check)]
    if case in ("check_after", "verify_check_after", "failed_tail"):
        calls.append(job("tail", wait_for="until-exit", timeout_ms=5000))
        if case != "failed_tail":
            calls.append(shell(check))
    return calls, shell(check)


class Model(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        state = self.server
        delta, reason = {"content": "Finished."}, "stop"
        if body.get("stream") and body.get("tools"):
            if state.calls:
                name, args = state.calls.pop(0)
                if state.case == "foreground_stop" and name == "bash":
                    wait_for(state.peer.workspace / "late.txt")
                fn = dict(name=name, arguments=json.dumps(args))
                call = dict(id="call_" + str(len(state.calls)), type="function", index=0, function=fn)
                delta, reason = dict(role="assistant", tool_calls=[call]), "tool_calls"
            elif state.case:
                case, state.case = state.case, None
                tools = [m["content"] for m in body["messages"] if m["role"] == "tool"]
                state.last_tool = tools[-1] if tools else ""
                if case not in ("read_only", "verify_no_write"):
                    wait_for(state.peer.workspace / "late.txt")
                time.sleep(1.2 if case == "timeout" else .12)
                if case == "cut":
                    state.peer.proc.kill()
                    return
                if case == "cancel":
                    cancel = dict(jsonrpc="2.0", method="session/cancel", params=dict(sessionId=state.sid))
                    state.peer.proc.stdin.write((json.dumps(cancel) + "\n").encode())
                    state.peer.proc.stdin.flush()
                    time.sleep(.1)
        chunks = [dict(delta=delta), dict(delta={}, finish_reason=reason)]
        data = "".join("data: " + json.dumps(dict(choices=[dict(index=0, **c)])) + "\n\n" for c in chunks)
        raw = (data + "data: [DONE]\n\n").encode()
        try:
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
        except (BrokenPipeError, ConnectionResetError):
            pass


def wait_for(path):
    end = time.monotonic() + 18
    while not path.exists() and time.monotonic() < end:
        time.sleep(.001)
    assert path.exists(), path


def repair_fifo(path):
    wait_for(path)
    time.sleep(.04)
    path.unlink()


class InterruptedPeer(Peer):
    def close(self):
        if self.proc.poll() != -9:
            return super().close()
        self.proc.stdin.close()
        self.reader.join(timeout=3)
        self.proc.stdout.close()


def validate(row, prepared, results, legacy):
    title, reply = row["case"], row["initial"]
    case = title.removeprefix("strict_")
    terms, starts, exits = row["terminals"], row["starts"], row["exits"]
    if case == "cut":
        assert not exits and not terms and reply.get("killed")
        return
    event, = exits
    assert event["run"] == event["source_run"] == prepared[0]["identity"]["admission"]["run_id"]
    assert event["observation_incomplete"] == (case in GAPS)
    if legacy:
        assert not starts
        return
    assert event["task_id"] == starts[0]["task_id"] and len(starts) == 1
    assert all(event[k] for k in ("process_settled", "execution_future_released", "output_facts_retained"))
    assert 1 <= event["observation_attempts"] <= 3
    if case in GAPS:
        assert not terms and event["task_id"] in reply["error"]["message"]
        if case == "count_budget" and event["observation_timed_out"]:
            # On slower disks the observation may reach its deadline before the path cap.
            assert event["effects"]["completeness"] == "incomplete"
        elif case in ("budget", "count_budget"):
            assert event["effects"].get("budget_exceeded") and event["observation_attempts"] == 1, event
        else:
            assert event["observation_attempts"] == 3
    elif title == "strict_verify":
        assert not terms and "late.txt" in reply["error"]["data"]["message"]
    elif case == "cancel":
        assert not terms and reply["result"]["stopReason"] == "cancelled"
    else:
        expected = "verified" if case in CHECKED else "narrative" if case == "read_only" else "unverified"
        assert terms == [expected], row
    if case == "transient":
        assert event["observation_attempts"] > 1
    if case in ("close", "cancel", "timeout", "foreground_stop"):
        assert event["exit_code"] is None and not event["output_complete"]
        assert event["disposition"] == ("timed_out" if case == "timeout" else "cancelled")
    else:
        assert event["exit_code"] == (17 if case in ("failed", "failed_tail") else 0)
    if case == "failed_tail":
        assert results[-1]["outcome"] == "failed" and results[-1]["exit_code"] == 17
        assert "Tool exit code: 17" in row["last_tool"] and "failed (exit status 17)" in row["last_tool"]
    else:
        assert all(r["outcome"] == "succeeded" for r in results)
    if case not in ("budget", "count_budget", "read_only", "verify_no_write"):
        assert [c["path"] for c in event["effects"]["changes"]] == ["late.txt"]


def run(binary, root, title, server, legacy):
    case = title.removeprefix("strict_")
    server.calls, check = plan(root, case)
    expected_calls = len(server.calls)
    server.case = case
    acl = ('default_model="fixture/disabled"\nproviders "fixture" { api_key="synthetic" '
           f'base_url="http://127.0.0.1:{server.server_port}/v1" models "disabled" {{}} }}\n'
           'memory {llm_extraction=false}\n')
    params = dict(cwd=str(root / "workspace"), mcpServers=[])
    if title.startswith("strict_"):
        params["_meta"] = dict(asterHost=dict(completionPolicy="contract_enforced"))
    pipe = root / "workspace/transient.pipe"
    if case == "transient":
        Thread(target=repair_fifo, args=(pipe,), daemon=True).start()
    with InterruptedPeer(legacy or binary, root, acl=acl) as peer:
        server.peer = peer
        sid = server.sid = peer.rpc("session/new", params)["result"]["sessionId"]
        assert "result" in peer.rpc("session/set_mode", dict(sessionId=sid, modeId="yolo"))
        prompt = dict(sessionId=sid, prompt=[dict(type="text", text="Run and check the writer.")])
        try:
            reply = peer.rpc("session/prompt", prompt)
        except EOFError:
            assert case == "cut" and peer.proc.wait(timeout=5) == -9
            reply = {"killed": True}
        log, = root.rglob(sid + ".jsonl")

        def facts(kind):
            return [f["payload"] for f in map(json.loads, log.read_bytes().splitlines()) if f["type"] == kind]

        starts = [e for e in facts("background.output") if e.get("event") == "started"]
        exits = [e for e in facts("background.output") if e.get("event") == "exited"]
        results = [e["receipt"] for e in facts("tool.result")]
        prepared = [e["prepared"] for e in facts("tool.prepared")]
        assert [p["identity"] for p in prepared] == [r["identity"] for r in results]
        assert len(results) == expected_calls
        terms = [e["terminal"] for e in facts("turn.complete")]
        row = dict(case=title, initial=reply, terminals=terms, starts=starts, exits=exits,
                   outcomes=[r["outcome"] for r in results], last_tool=server.last_tool)
    if case not in ("read_only", "verify_no_write"):
        assert (root / "workspace/late.txt").read_text() == "late"
    validate(row, prepared, results, legacy)
    params["sessionId"] = sid
    with Peer(binary, root, acl=acl) as peer:
        server.peer = peer
        meta = peer.rpc("session/load", params)["result"]["_meta"]
        assert "result" in peer.rpc("session/set_mode", dict(sessionId=sid, modeId="yolo"))
        if case in GAPS or case == "cut":
            origin = exits[0] if legacy else starts[0]
            run_id = origin["source_run"]
            debt = [f"background:{len(run_id)}:{run_id}:{origin['task_id']}"]
            assert meta["interruptedTurnUnresolvedTool"] and meta["unresolvedObligationIds"] == debt
            method, args = "_aster/session/reconcile_effects/v1", dict(sessionId=sid, recoverRun=True)
            if pipe.exists():
                assert "error" in peer.rpc(method, args)
            server.calls = [check]
            blocked = peer.rpc("session/prompt", prompt)["error"]["data"]
            assert blocked["kind"] == "tool_effect_unresolved"
            assert blocked["recovery"]["unresolvedObligationIds"] == debt
            assert facts("tool.result")[-1]["receipt"]["outcome"] == "denied"
            if pipe.exists():
                pipe.unlink()
            ack = row["ack"] = peer.rpc(method, args)["result"]
            assert ack["reconciledObligations"] == debt and not ack["alreadyClear"]
            assert ack["workspaceDigest"].startswith("sha256:") and len(ack["workspaceDigest"]) == 71
            again = peer.rpc(method, args)["result"]
            assert again["alreadyClear"] and not again["reconciledObligations"]
        server.calls = [check]
        assert peer.rpc("session/prompt", prompt)["result"]["stopReason"] == "end_turn"
        assert not server.calls and facts("tool.result")[-1]["receipt"]["outcome"] == "succeeded"
        row["followup"] = facts("turn.complete")[-1]["terminal"]
        expected = "narrative" if case in CHECKED | {"read_only", "budget", "count_budget", "cut"} else "verified"
        assert row["followup"] == expected, row
    if case in ("verify_fifo", "cut"):
        with Peer(binary, root, acl=acl) as peer:
            server.peer = peer
            meta = peer.rpc("session/load", params)["result"]["_meta"]
            assert not meta["interruptedTurnUnresolvedTool"] and not meta["unresolvedObligationIds"]
            assert "result" in peer.rpc("session/set_mode", dict(sessionId=sid, modeId="yolo"))
            server.calls = [check]
            assert peer.rpc("session/prompt", prompt)["result"]["stopReason"] == "end_turn"
            assert (peer.workspace / "late.txt").read_text() == "late"
    return row


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--legacy-binary", type=Path, help="Also open successful and incomplete legacy records")
    args = parser.parse_args()
    if not __debug__ or os.name != "posix":
        parser.error("Run on POSIX with assertions enabled")
    output = args.output.resolve()
    output.mkdir(exist_ok=True, parents=True)
    binary = args.binary.resolve(strict=True)
    tests = [(name, None) for name in CASES]
    if args.legacy_binary:
        tests += [(name, args.legacy_binary.resolve()) for name in ("normal", "fifo", "verify_fifo")]
    rows = []
    for name, legacy in tests:
        label = ("legacy-" if legacy else "") + name
        with TemporaryDirectory(dir=output) as tmp, ThreadingHTTPServer(("127.0.0.1", 0), Model) as server:
            Thread(target=server.serve_forever, daemon=True).start()
            try:
                row = run(binary, Path(tmp), name, server, legacy)
            finally:
                server.shutdown()
            (output / (label + ".json")).write_text(json.dumps(row, indent=2) + "\n")
            rows.append(label)
            print("passed", label, flush=True)
    summary = dict(sha256=hashlib.sha256(binary.read_bytes()).hexdigest(), passed=len(rows), cases=rows)
    if args.legacy_binary:
        summary["legacy_sha256"] = hashlib.sha256(args.legacy_binary.read_bytes()).hexdigest()
    (output / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")


if __name__ == "__main__":
    main()
