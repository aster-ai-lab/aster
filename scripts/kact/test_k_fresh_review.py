"""Drive real unattended admission slices through an unusable summary."""
import json
import os
from pathlib import Path
import tempfile
import threading
import unittest

import replay
from session_contracts import Peer
from toolchain import EXE

MAX_FRAME = 4 * 1024 * 1024


def scripted_sse(delta, finish_reason="stop"):
    choices = [{"index": 0, "delta": delta}]
    choices.append({"index": 0, "delta": {}, "finish_reason": finish_reason})
    body = "".join("data: " + json.dumps({"choices": [choice]}, ensure_ascii=False) + "\n\n"
                    for choice in choices)
    return (body + "data: [DONE]\n\n").encode()


def tool_delta(calls):
    return {"role": "assistant", "tool_calls": [
        {"index": index, "id": call_id, "type": "function",
         "function": {"name": name, "arguments": json.dumps(args, ensure_ascii=False)}}
        for index, (call_id, name, args) in enumerate(calls)
    ]}


class ScriptedModel(replay.BaseHTTPRequestHandler):
    """Deterministic OpenAI stream for admission and refusal recovery paths."""

    def log_message(self, *args):
        pass

    def do_POST(self):
        size = int(self.headers.get("Content-Length", "-1"))
        if self.path != "/v1/chat/completions" or not 0 < size <= MAX_FRAME:
            return self.send_error(400)
        request = json.loads(self.rfile.read(size))
        self.server.requests.append(request)
        if request.get("stream") is not True:
            return self.send_error(400)
        response = self.server.next_response(request, len(self.server.requests) - 1)
        body = scripted_sse(response[0], response[1])
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires the K pair")
class FreshReview(unittest.TestCase):
    def test_rejected_summary(self):
        for reason, response in [
            ("empty_summary", (dict(content=""), "stop")),
            ("tool_call", (tool_delta([("unexpected", "write", dict(file_path="bad.txt", content="no"))]), "tool_calls")),
            ("oversized_summary", (dict(content="x" * 65537), "stop")),
        ]:
            with self.subTest(reason=reason):
                self.check_recovery(reason, response)

    def check_recovery(self, reason, response):
        reviews = []

        def respond(request, index):
            if "context-compaction engine" in str(request["messages"][0]):
                reviews.append(index)
                return response
            if index == 0:
                return tool_delta([(f"write-{i}", "write", dict(file_path=f"result-{i}", content="done"))
                                   for i in range(2)]), "tool_calls"
            if index in (2, 4, 6, 8):
                return tool_delta([(f"read-{index}", "read", dict(file_path=f"source-{index}"))]), "tool_calls"
            return dict(content="end of attempt"), "stop"

        with tempfile.TemporaryDirectory(prefix="Review 回放 ") as tmp, \
                replay.ThreadingHTTPServer(("127.0.0.1", 0), ScriptedModel) as model:
            model.requests = []
            model.next_response = respond
            threading.Thread(target=model.serve_forever, daemon=True).start()
            try:
                root = Path(tmp).resolve()
                result = root / "result.json"
                flags = ("--unattended", "--no-goal-continuation", "--engineering-policy", "none",
                         "--result-file", str(result))
                binary = Path(os.environ["ASTER_K_PAIR"]).resolve() / ("aster-acp" + EXE)
                acl = ('default_model="mock/base"\nproviders "mock" { api_key="synthetic" '
                       f'base_url="http://127.0.0.1:{model.server_port}/v1" '
                       'models "base" {} }\nmemory { llm_extraction=false }\n')
                with Peer(binary, root, flags=flags, acl=acl) as peer:
                    work = peer.workspace
                    for i in (2, 4, 6, 8):
                        (work / f"source-{i}").write_text(f"fixture-{i}", encoding="utf-8")
                    sid = peer.rpc("session/new", dict(cwd=str(work), mcpServers=[]))["result"]["sessionId"]
                    packet = peer.rpc("session/prompt", dict(sessionId=sid, prompt=[dict(type="text", text="verify")]))
                    self.assertEqual(packet["result"]["stopReason"], "end_turn")
                self.assertEqual(len(reviews), 1)
                review = reviews[0]
                self.assertFalse(model.requests[review].get("tools"))
                self.assertIn("fixture-2", str(model.requests[review + 1]["messages"]))
                self.assertFalse((work / "bad.txt").exists())
                for i in range(2):
                    self.assertEqual((work / f"result-{i}").read_text(encoding="utf-8"), "done")
                self.assertEqual(json.loads(result.read_text(encoding="utf-8"))["outcome"], "succeeded")
                journal, = root.rglob("*.jsonl")
                rows = [json.loads(line) for line in journal.read_text(encoding="utf-8").splitlines()]
                self.assertNotIn("compaction.done", [r["type"] for r in rows])
                self.assertEqual([r["payload"] for r in rows if r["type"] == "compaction.skipped"],
                                 [dict(reason=reason)])
            finally:
                model.shutdown()
