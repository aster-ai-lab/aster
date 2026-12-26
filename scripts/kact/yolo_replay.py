"""Local real-ACP approval regression. Invalid proxy prevents any external search."""
import argparse
import tempfile
from http.server import ThreadingHTTPServer
from pathlib import Path
from threading import Thread

from session_contracts import Peer
from tool_contracts import Playback, Spec, execute


class Interactive(Peer):
    mode = "default"

    def rpc(self, method, params):
        result = super().rpc(method, params)
        if method == "session/new":
            sid = result["result"]["sessionId"]
            if "result" not in super().rpc("session/set_mode", dict(sessionId=sid, modeId=self.mode)):
                raise ValueError("Mode rejected")
        return result


def check(binary):
    args = dict(query="今天的热搜是什么？", proxy="invalid")
    cases = [
        Spec("manual", "web_search", args, decline=True),
        Spec("automatic", "web_search", args, success=False, required=("proxy must include",)),
        Spec("write", "write", dict(file_path="sample/file.txt", content="ok"),
             after={"file.txt": "ok"}),
        Spec("hard", "bash", dict(command="sudo true"), success=False,
             required=("catastrophic_operation",)),
        Spec("manual_again", "web_search", args, decline=True),
    ]
    with ThreadingHTTPServer(("127.0.0.1", 0), Playback) as server:
        server.debug = False
        Thread(target=server.serve_forever, daemon=True).start()
        try:
            rows = []
            with tempfile.TemporaryDirectory() as tmp:
                acl = ('default_model="unused/disabled"\nproviders "unused" { api_key="synthetic" '
                       'base_url="http://127.0.0.1:%d/v1" models "disabled" {} }\n' % server.server_port)
                with Interactive(binary.resolve(), Path(tmp), acl=acl) as peer:
                    for spec in cases:
                        peer.mode = "default" if spec.decline else "yolo"
                        rows.append(execute(peer, server, spec, True))
        finally:
            server.shutdown()
    for row in rows:
        print(row["case"], row["status"], row["permission"], row["errors"])
        if not row["ok"]:
            print(row["observation"][:250])
    if len(rows) != len(cases) or not all(row["ok"] for row in rows):
        raise ValueError("YOLO approval replay failed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    check(parser.parse_args().binary)
