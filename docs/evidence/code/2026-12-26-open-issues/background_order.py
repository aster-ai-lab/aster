"""Exercise two writes to the same file, delayed terminal delivery and cold replay."""
import hashlib
import json
import os
import sys
import time
from http.server import ThreadingHTTPServer
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Thread

from background_recovery import Model, Peer, shell, wait_for


class OrderedModel(Model):
    def do_POST(self):
        state = self.server
        if state.case:
            document = state.peer.workspace / "late.txt"
            if len(state.calls) == state.count - 1:
                wait_for(document)
                time.sleep(.3)
                assert document.read_bytes() == b"old"
            if len(state.calls) == 1:
                assert document.read_bytes() == b"new"
                if state.edit == "mode":
                    document.chmod(0o700)
                elif state.edit != "none":
                    document.write_text(state.edit)
                state.observed = True
        super().do_POST()


def write(name, text):
    return "background", dict(action="start", name=name, command=f"printf {text} > late.txt")


def tail(name):
    return "background", dict(action="tail", name=name, wait_for="until-exit", timeout_ms=5000)


def trial(binary, root, server, order, edit):
    server.case, server.edit, server.observed = order, edit, False
    server.calls = [write("one", "old")]
    if order == "foreground":
        server.calls += [("write", dict(file_path="late.txt", content="new")), tail("one")]
    else:
        order_ids = ("two", "one") if order == "reverse" else ("one", "two")
        server.calls += [write("two", "new"), *(tail(n) for n in order_ids)]
    check = shell("test -s late.txt")
    server.calls.append(check)
    server.count = len(server.calls)
    acl = f'''default_model="unused/disabled"
import_accounts=[]
providers "unused" {{ api_key="synthetic" base_url="http://127.0.0.1:{server.server_port}/v1" models "disabled" {{}} }}
memory {{llm_extraction=false}}
'''
    with Peer(binary, root, acl=acl) as peer:
        server.peer = peer
        params = dict(cwd=str(peer.workspace), mcpServers=[],
                      _meta=dict(asterHost=dict(completionPolicy="contract_enforced")))
        sid = peer.rpc("session/new", params)["result"]["sessionId"]
        params["sessionId"] = sid
        assert "result" in peer.rpc("session/set_mode", dict(sessionId=sid, modeId="yolo"))
        prompt = dict(sessionId=sid, prompt=[dict(type="text", text="Write and check the file.")])
        reply = peer.rpc("session/prompt", prompt)
        assert server.observed and not server.calls
        log, = root.rglob(sid + ".jsonl")

        def facts(kind):
            return [f["payload"] for f in map(json.loads, log.read_bytes().splitlines()) if f["type"] == kind]

        exits = [row for row in facts("background.output") if row.get("event") == "exited"]
        names = [row["name"] for row in exits]
        assert names == (["one"] if order == "foreground" else list(order_ids)), names
        assert all(row["exit_code"] == 0 and not row["observation_incomplete"] for row in exits)
        terms = [entry["terminal"] for entry in facts("turn.complete")]
        assert terms == (["verified"] if edit == "none" else []), (order, edit, terms)
        if edit == "none":
            assert reply["result"]["stopReason"] == "end_turn"
        else:
            assert "late.txt" in reply["error"]["data"]["message"]
    with Peer(binary, root, acl=acl) as peer:
        server.peer, server.calls, server.case = peer, [check], None
        assert "result" in peer.rpc("session/load", params)
        assert "result" in peer.rpc("session/set_mode", dict(sessionId=sid, modeId="yolo"))
        reply = peer.rpc("session/prompt", prompt)
        assert not server.calls
        replay = [entry["terminal"] for entry in facts("turn.complete")]
        assert replay == (["verified", "narrative"] if edit == "none" else []), (order, edit, replay)
        if edit != "none":
            assert "late.txt" in reply["error"]["data"]["message"]
    print(order, edit, names, terms, replay, flush=True)


if __name__ == "__main__":
    if not __debug__ or os.name != "posix" or len(sys.argv) != 2:
        raise SystemExit("Run python3 background_order.py /path/to/aster-acp on POSIX with assertions enabled")
    binary = Path(sys.argv[1]).resolve(strict=True)
    print(hashlib.sha256(binary.read_bytes()).hexdigest())
    for order in ("forward", "reverse", "foreground"):
        for edit in ("none", "old", "bad", "mode"):
            with TemporaryDirectory() as tmp, ThreadingHTTPServer(("127.0.0.1", 0), OrderedModel) as server:
                Thread(target=server.serve_forever, daemon=True).start()
                try:
                    trial(binary, Path(tmp), server, order, edit)
                finally:
                    server.shutdown()
