"""Verify same-turn parent and child prefix bytes at the provider HTTP boundary."""
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import sys
import tempfile
import threading

sys.path.insert(0, str(Path(__file__).resolve().parents[4] / "scripts/kact"))
from session_contracts import Peer


def history(raw, messages, *, child):
    # Compare the original wire bytes. A child's system and last user task differ by design.
    assert messages[0]["role"] == "system"
    cursor = raw.index('"messages":[') + len('"messages":[')
    decoder = json.JSONDecoder()
    boundaries = []
    for message in messages:
        decoded, end = decoder.raw_decode(raw, cursor)
        assert decoded == message
        boundaries.append((cursor, end))
        cursor = end + 1
    return raw[boundaries[1][0]:boundaries[-2 if child else -1][1]].encode()


class Provider(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        raw = self.rfile.read(int(self.headers["Content-Length"])).decode()
        request = json.loads(raw)
        server = self.server
        tools = {tool["function"]["name"] for tool in request.get("tools", [])}
        delta = dict(content=getattr(server, "answer", "FINISHED"))
        reason = "stop"
        if request.get("stream") and "task" in tools:
            index = len(server.parents)
            server.parents.append(raw)
            if index < len(server.steps):
                name, args = server.steps[index]
                assert name in tools
                function = dict(name=name, arguments=json.dumps(args, ensure_ascii=False))
                call = dict(index=0, id=f"step{index}", type="function", function=function)
                delta = dict(role="assistant", tool_calls=[call])
                reason = "tool_calls"
            elif server.background:
                assert server.started.wait(timeout=15)
        elif request.get("stream") and tools:
            server.children.append(raw)
            server.started.set()

        usage = dict(prompt_tokens=64, completion_tokens=16, total_tokens=80)
        if request.get("stream"):
            choices = [dict(index=0, delta=delta), dict(index=0, delta={}, finish_reason=reason)]
            body = "".join("data: " + json.dumps(dict(choices=[choice])) + "\n\n" for choice in choices)
            body += "data: " + json.dumps(dict(choices=[], usage=usage)) + "\n\ndata: [DONE]\n\n"
        else:
            message = dict(role="assistant", content='{"intent":"GeneralPurpose"}')
            body = json.dumps(dict(id="fixture", object="chat.completion", usage=usage,
                                   choices=[dict(index=0, message=message, finish_reason="stop")]))
        data = body.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream" if request.get("stream") else "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def check(binary, mode, folded, background):
    task = dict(agent="explore", description="Check", prompt="Inspect the observation", background=background)
    if mode:
        task["context_mode"] = mode
    with ThreadingHTTPServer(("127.0.0.1", 0), Provider) as server, tempfile.TemporaryDirectory() as tmp:
        server.parents = []
        server.children = []
        server.background = background
        server.started = threading.Event()
        server.steps = []
        if folded:
            server.steps.extend([
                ("scope_open", {"summary": "First scope"}),
                ("scope_next", {"summary": "Second scope", "memory": "Folded marker"}),
            ])
        server.steps.extend([
            ("read", {"file_path": "本轮 observation.txt"}),
            ("task", {"tasks": [task]}),
        ])
        acl = f'''default_model="mock/test"
import_accounts=[]
project_doc_max_bytes=0
memory {{ llm_extraction=false }}
providers "mock" {{
 protocol="openai"
 base_url="http://127.0.0.1:{server.server_port}/v1"
 api_key="synthetic"
 models "test" {{}}
}}
'''
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        try:
            with Peer(binary, Path(tmp).resolve(), acl=acl) as peer:
                (peer.workspace / "本轮 observation.txt").write_text("同轮工具回执-42", encoding="utf-8")
                sid = peer.rpc("session/new", dict(cwd=str(peer.workspace), mcpServers=[]))["result"]["sessionId"]
                assert "result" in peer.rpc("session/set_mode", dict(sessionId=sid, modeId="yolo"))
                response = peer.rpc("session/prompt", dict(sessionId=sid, prompt=[
                    dict(type="text", text="Current parent turn 731")]))
                assert response["result"]["stopReason"] == "end_turn"
        finally:
            server.shutdown()
            thread.join()
        assert len(server.parents) == len(server.steps) + 1
        child_raw, = server.children
        child = json.loads(child_raw)
        assert not {"scope_open", "scope_next", "scope_close", "task"}.intersection(
            tool["function"]["name"] for tool in child["tools"])
        child_messages = child["messages"]
        assert child_messages[-1]["role"] == "user"
        prompt = child_messages[-1]["content"]
        assert prompt.endswith(task["prompt"])
        if mode == "prefix_fork":
            parent_raw = server.parents[-2]
            expected = history(parent_raw, json.loads(parent_raw)["messages"], child=False)
            assert b"Current parent turn 731" in expected and "同轮工具回执-42".encode() in expected
            assert expected == history(child_raw, child_messages, child=True)
            if folded:
                assert b"Folded marker" in expected and b"Kernel Facts for scope s_1" in expected
                assert "parent scope s_2;" in prompt
                edge = expected.index(b',{"role":"assistant","content":"[Active scope s_2 opened')
                assert "sha256:" + hashlib.sha256(expected[:edge]).hexdigest() in prompt
            else:
                assert "parent scope root;" in prompt
                assert "sha256:" + hashlib.sha256(expected).hexdigest() in prompt
        else:
            assert len(child_messages) == 2 and prompt == task["prompt"]
        print("PASS", mode or "default", "folded" if folded else "plain",
              "background" if background else "foreground", flush=True)


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Assertions required")
    binary = Path(sys.argv[1]).resolve(strict=True)
    for case in [("prefix_fork", False, False), ("prefix_fork", True, False),
                 ("prefix_fork", True, True), ("isolated", True, False), ("", False, False)]:
        check(binary, *case)
