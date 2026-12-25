"""Verify ScopeTree load, compaction lineage and closed context over real ACP."""
from http.server import ThreadingHTTPServer
import json
from pathlib import Path
import sys
import tempfile
import threading

from fork import Peer, Provider


SUMMARY = "Measure the warehouse"
UPDATE = "_aster/session/scope_tree/update"


class ProjectionPeer(Peer):
    def _read(self):
        self.wire = []
        try:
            for line in self.proc.stdout:
                packet = json.loads(line)
                self.wire.append(packet)
                self.messages.put(packet)
        finally:
            self.messages.put(None)

    def load(self, sid=None):
        params = dict(cwd=str(self.workspace), mcpServers=[])
        if sid is not None:
            params["sessionId"] = sid
        result = self.rpc("session/load" if sid else "session/new", params)
        assert "result" in result, result
        self.sid = sid or result["result"]["sessionId"]
        assert self.wire[0]["result"]["_meta"]["aster/scopeTree"] is True
        # An ordered RPC fences the post-load notifications without a sleep.
        assert self.rpc("_aster/health", {})["result"]["ok"]
        notifications = [packet for packet in self.wire if packet.get("method") == UPDATE]
        if notifications:
            assert self.wire.index(result) < self.wire.index(notifications[0])
        return self.sid

    def trees(self):
        trees = []
        for event in self.wire:
            if event.get("method") == UPDATE:
                params = event["params"]
                assert params["sessionId"] == self.sid
                tree = params["scopeTree"]
                assert tree["schema"] == "aster.code.scope-tree-snapshot.v1"
                trees.append(tree)
        return trees

    def prompt(self, server, text, *steps):
        server.steps = steps
        server.parents.clear()
        assert "result" in self.rpc("session/set_mode", dict(sessionId=self.sid, modeId="yolo"))
        reply = self.rpc("session/prompt", dict(sessionId=self.sid, prompt=[dict(type="text", text=text)]))
        assert reply["result"]["stopReason"] == "end_turn", reply
        assert len(server.parents) == len(steps) + 1 and not server.children
        return [json.loads(raw)["messages"] for raw in server.parents]


def check_closed(messages, memory):
    assert not any(m["role"] == "tool" or m.get("tool_calls") for m in messages)
    text = json.dumps(messages, ensure_ascii=False)
    assert memory in text and text.count("[Kernel Facts for scope s_1]") == 1


def exercise(binary, server, root, acl, memory):
    with ProjectionPeer(binary, root, acl=acl) as peer:
        sid = peer.load()
        peer.prompt(server, "Describe the current project.")
        assert not peer.trees()
    with ProjectionPeer(binary, root, acl=acl) as peer:
        peer.load(sid)
        assert not peer.trees()
        peer.prompt(server, "Start measuring.", ("scope_open", {"summary": SUMMARY}))
        opened, = peer.trees()
        assert opened["active_scope_id"] == "s_1" and opened["active_depth"] == 1
        assert opened["nodes"][0]["status"] == "open"
        result = peer.rpc("_aster/compact_conversation", dict(
            sessionId=sid, mode="deterministic_snapshot", snapshotMaxBytes=256))
        assert result.get("result") == {}, result

    path, = root.rglob(f"{sid}.jsonl")
    facts = [json.loads(line) for line in path.read_bytes().splitlines()]
    compact, = [f for f in facts if f["type"] == "compaction.done"]
    payload = compact["payload"]
    barrier = payload["barrier"]
    assert barrier["schema"] == "aster.code.compact-barrier.v1"
    assert barrier["cut_seq"] == compact["seq"] - 1
    active, = barrier["active_stack"]
    assert active["scope_id"] == "s_1" and active["summary"] == SUMMARY
    assert "## Active Scope Lineage" in payload["summary"] and SUMMARY in payload["summary"]

    with ProjectionPeer(binary, root, acl=acl) as peer:
        peer.load(sid)
        restored, = peer.trees()
        assert restored["active_scope_id"] == "s_1" and restored["active_depth"] == 1
        assert restored["nodes"][0]["summary"] == SUMMARY
        before, after = peer.prompt(server, "Finish measuring.", ("scope_close", {"memory": memory}))
        assert "## Active Scope Lineage" in json.dumps(before)
        check_closed(after, memory)
        _, closed = peer.trees()
        assert closed["active_depth"] == 0 and not closed.get("active_scope_id")
        node, = closed["nodes"]
        assert node["scope_id"] == "s_1" and node["status"] == "closed"
        assert node["memory"] == memory.encode()[:256].decode("utf-8", errors="ignore")
    facts = [json.loads(line) for line in path.read_bytes().splitlines()]
    close, = [f for f in facts if f["type"] == "scope.close"]
    assert close["payload"]["memory"] == memory
    with ProjectionPeer(binary, root, acl=acl) as peer:
        peer.load(sid)
        reloaded, = peer.trees()
        assert reloaded["nodes"][0]["memory"] == node["memory"]
        final, = peer.prompt(server, "Report the results.")
        check_closed(final, memory)
        assert len(peer.trees()) == 1
    print("PASS compact, restore, close, infer and reload", len(memory.encode()), "memory bytes")


def run(binary):
    with ThreadingHTTPServer(("127.0.0.1", 0), Provider) as server:
        server.background = False
        server.parents = []
        server.children = []
        server.started = threading.Event()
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
            for memory in ("库存 27", "测" * 100 + " hidden tail"):
                with tempfile.TemporaryDirectory() as tmp:
                    exercise(binary, server, Path(tmp).resolve(), acl, memory)
        finally:
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Assertions required")
    run(Path(sys.argv[1]).resolve(strict=True))
