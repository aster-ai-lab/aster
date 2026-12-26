"""Replay a failed model request after a tool result and inspect the next prompt."""
import argparse
import json
import socket
import tempfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Thread

from session_contracts import Peer


class Model(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        delta, stop = dict(content="done"), "stop"
        if request.get("stream") and request.get("tools"):
            seq = self.server.phase
            if seq in ("thinking", "stuck"):
                self.server.attempts += 1
                delta = dict(role="assistant", reasoning_content="thinking-only")
                stop = "length"
                if seq == "thinking":
                    self.server.phase = "repair"
            elif seq in ("large", "repeat"):
                self.server.attempts += 1
                delta = dict(role="assistant", tool_calls=[dict(index=0, id="partial", type="function",
                    function=dict(name="write", arguments='{"file_path":"pelican.html","content":"partial'))])
                if seq == "large":
                    self.server.phase = "repair"
                stop = "length"
            elif seq == "repair":
                self.server.repair = request["messages"]
                delta = dict(role="assistant", tool_calls=[dict(index=0, id="short", type="function",
                    function=dict(name="write", arguments=json.dumps(dict(file_path="pelican.html", content="ok"))))])
                self.server.phase = "done"
                stop = "tool_calls"
            elif seq in ("task", "cycle", "cancel"):
                if seq == "cycle":
                    self.server.attempts += 1
                    if self.server.attempts > 12:
                        self.send_error(400)
                        return
                delta = dict(role="assistant", tool_calls=[dict(index=0, id="call_check", type="function",
                    function=dict(name="read", arguments=json.dumps(dict(file_path="note.txt"))))])
                if seq == "task":
                    self.server.phase = "interrupt"
                elif seq == "cancel":
                    self.server.phase = "after_read"
                stop = "tool_calls"
            elif seq == "after_read":
                # The tool result in the next request is our fence. Cancel while that request is open.
                assert any(m["role"] == "tool" and "settled-result" in str(m["content"]) for m in request["messages"])
                self.server.stdin.write(self.server.cancel)
                self.server.stdin.flush()
                self.connection.settimeout(5)
                try:
                    self.connection.recv(1)
                except (socket.timeout, ConnectionResetError):
                    pass
                self.close_connection = True
                return
            elif seq == "interrupt":
                self.send_error(400)
                return
            elif seq == "followup":
                self.server.messages = request["messages"]
        choices = [dict(index=0, delta=delta), dict(index=0, delta={}, finish_reason=stop)]
        body = "".join("data: " + json.dumps(dict(choices=[choice])) + "\n\n" for choice in choices)
        data = (body + "data: [DONE]\n\n").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def explicit_resume(binary, root, acl, server, scenario):
    request = [dict(type="text", text="original-task")]
    if scenario == "image":
        request.append(dict(type="image", mimeType="image/png",
                            data="iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
    with Peer(binary, root, acl=acl) as peer:
        (peer.workspace/"note.txt").write_text("settled-result", encoding="utf-8")
        sid = peer.rpc("session/new", dict(cwd=str(peer.workspace), mcpServers=[]))["result"]["sessionId"]
        server.attempts = 0
        server.phase = {"cycle": "cycle", "consecutive": "task", "image": "interrupt", "cancel": "cancel"}[scenario]
        if scenario == "cancel":
            server.stdin = peer.proc.stdin
            server.cancel = json.dumps(dict(jsonrpc="2.0", method="session/cancel",
                                            params=dict(sessionId=sid))).encode() + b"\n"
        reply = peer.rpc("session/prompt", dict(sessionId=sid, prompt=request))
        if scenario == "cancel":
            assert reply["result"]["stopReason"] == "cancelled"
        else:
            assert "error" in reply
        if scenario == "cycle":
            assert "duplicate_tool_call" in str(reply["error"]) and 1 < server.attempts <= 12
        elif scenario == "consecutive":
            assert server.phase == "interrupt"
            again = peer.rpc("session/prompt", dict(sessionId=sid, prompt=[dict(type="text", text="another-task")]))
            assert "error" in again
        (peer.workspace/"note.txt").write_text("do-not-replay", encoding="utf-8")
    log, = root.rglob(sid+".jsonl")
    original = log.read_bytes()
    facts = [json.loads(line) for line in original.splitlines()]
    receipts = [row["payload"] for row in facts if row["type"] == "tool.result"]
    with Peer(binary, root, acl=acl) as peer:
        load = peer.rpc("session/load", dict(cwd=str(peer.workspace), sessionId=sid, mcpServers=[]))
        status = peer.rpc("_aster/session/prompt_status/v1", dict(sessionId=sid, promptId="cold"))["result"]
        expected = scenario != "image"
        assert load["result"]["_meta"]["interruptedTurnResumable"] is expected
        assert status["durableState"] == ("resumable" if expected else "idle")
        server.phase = "followup"
        server.messages = []
        resume = dict(sessionId=sid, prompt=[dict(type="text", text="")],
                      _meta={"aster/resumeInterruptedTurn": True})
        result = peer.rpc("session/prompt", resume)
        if not expected:
            assert "error" in result and not server.messages and log.read_bytes() == original
            print(scenario, "unsupported image resume refused consistently")
            return
        assert result["result"]["stopReason"] == "end_turn"
        users = [m["content"] for m in server.messages if m["role"] == "user"]
        assert users == (["original-task", "another-task"] if scenario == "consecutive" else ["original-task"])
        tools = [m for m in server.messages if m["role"] == "tool"]
        # Multiple identical reads can legitimately settle before the loop detector fires.
        # Check the identity and outcome of every one, in journal order.
        ids = [r["toolCallId"] for r in receipts]
        assert ids and len(ids) == len(set(ids)) and any(r["ok"] for r in receipts)
        assert [m["tool_call_id"] for m in tools] == ids
        assert [call["id"] for m in server.messages for call in m.get("tool_calls", [])] == ids
        assert ["settled-result" in str(m["content"]) for m in tools] == [r["ok"] for r in receipts]
        assert "do-not-replay" not in str(server.messages)
        assert "error" in peer.rpc("session/prompt", resume)
        after = log.read_bytes()
        assert after.startswith(original)
        appended = [json.loads(line)["type"] for line in after[len(original):].splitlines()]
        assert appended.count("turn.complete") == 1
        assert not {"user.message", "tool.prepared", "tool.result"}.intersection(appended)
        print(scenario, "explicit resume", len(users), "users", len(tools), "observations, no replay")


def check(binary):
    with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(("127.0.0.1", 0), Model) as server:
        server.phase = "first"
        Thread(target=server.serve_forever, daemon=True).start()
        acl = ('default_model="unused/disabled"\nproviders "unused" { api_key="synthetic" '
               'base_url="http://127.0.0.1:%d/v1" models "disabled" {} }\n' % server.server_port)
        with Peer(binary.resolve(), Path(tmp), acl=acl) as peer:
            (peer.workspace/"note.txt").write_text("settled-observation")
            sid = peer.rpc("session/new", dict(cwd=str(peer.workspace), mcpServers=[]))["result"]["sessionId"]
            assert "result" in peer.rpc("session/set_mode", dict(sessionId=sid, modeId="yolo"))
            server.attempts = 0
            server.phase = "thinking"
            result = peer.rpc("session/prompt", dict(sessionId=sid, prompt=[dict(type="text", text="draw")]))
            assert result["result"]["stopReason"] == "end_turn" and server.attempts == 1
            assert "thinking-only" not in str(server.repair)
            assert (peer.workspace/"pelican.html").read_text() == "ok"
            (peer.workspace/"pelican.html").unlink()
            server.attempts = 0
            server.phase = "stuck"
            result = peer.rpc("session/prompt", dict(sessionId=sid, prompt=[dict(type="text", text="stuck")]))
            assert result["result"]["stopReason"] == "max_tokens" and server.attempts == 2
            assert not (peer.workspace/"pelican.html").exists()
            print("thinking-only truncation: recovered once, repeated limit stopped")
            server.attempts = 0
            server.phase = "large"
            result = peer.rpc("session/prompt", dict(sessionId=sid, prompt=[dict(type="text", text="make pelican")]))
            print("large", result.get("result", {}).get("stopReason"), result.get("error", {}).get("code"))
            assert result["result"]["stopReason"] == "end_turn"
            assert (peer.workspace/"pelican.html").read_text() == "ok"
            assert "expected_offset" in server.repair[-1]["content"] and "partial" not in str(server.repair[-1])
            server.attempts = 0
            server.phase = "repeat"
            (peer.workspace/"pelican.html").unlink()
            result = peer.rpc("session/prompt", dict(sessionId=sid, prompt=[dict(type="text", text="repeat")]))
            assert "error" in result and server.attempts == 2
            assert not (peer.workspace/"pelican.html").exists()
            print("repeated truncation: stopped after two attempts, no file")
            sid = peer.rpc("session/new", dict(cwd=str(peer.workspace), mcpServers=[]))["result"]["sessionId"]
            for phase, prompt in [("first", "hi"), ("task", "pelican-task")]:
                server.phase = phase
                reply = peer.rpc("session/prompt", dict(sessionId=sid, prompt=[dict(type="text", text=prompt)]))
                print(phase, reply.get("result", {}).get("stopReason"), reply.get("error", {}).get("code"))
                if phase == "task":
                    assert "error" in reply and server.phase == "interrupt"
                else:
                    assert reply["result"]["stopReason"] == "end_turn"
            (peer.workspace/"note.txt").write_text("changed-after-failure")
        with Peer(binary.resolve(), Path(tmp), acl=acl) as peer:
            loaded = peer.rpc("session/load", dict(cwd=str(peer.workspace), sessionId=sid, mcpServers=[]))
            assert "result" in loaded
            server.phase = "followup"
            result = peer.rpc("session/prompt", dict(sessionId=sid, prompt=[dict(type="text", text="继续")]))
            assert result["result"]["stopReason"] == "end_turn"
            messages = server.messages
            print([m["role"] for m in messages])
            assert sum(m["role"] == "user" and "pelican-task" in str(m["content"]) for m in messages) == 1
            assert sum(m["role"] == "tool" and "settled-observation" in str(m["content"]) for m in messages) == 1
            assert messages[-1]["role"] == "user" and "继续" in str(messages[-1]["content"])
            assert "changed-after-failure" not in str(messages)
            result = peer.rpc("session/prompt", dict(sessionId=sid, prompt=[dict(type="text", text="check")]))
            assert result["result"]["stopReason"] == "end_turn"
            assert sum(m["role"] == "tool" for m in server.messages) == 1
            assert sum(m["role"] == "user" and "pelican-task" in str(m["content"]) for m in server.messages) == 1
            print("reload, follow-up and subsequent request preserved the task and one settled receipt")
        for scenario in ("cycle", "consecutive", "image", "cancel"):
            with tempfile.TemporaryDirectory(prefix="恢复 会话 ", dir=tmp) as root:
                explicit_resume(binary.resolve(), Path(root), acl, server, scenario)
        server.shutdown()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    check(parser.parse_args().binary)
