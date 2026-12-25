"""Exercise the real K workspace boundary on sibling paths in YOLO mode. Run from repo root."""
from pathlib import Path
import json
import os
import sys
import tempfile
import threading
from http.server import ThreadingHTTPServer

sys.path.insert(0, str(Path("docs/evidence/code/2026-12-25-scope-tree-hardening").resolve()))
from fork import Peer, Provider


def check(binary, case):
    with ThreadingHTTPServer(("127.0.0.1", 0), Provider) as server, tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        server.parents = []
        server.children = []
        server.background = False
        server.started = threading.Event()
        server.steps = []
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
            with Peer(binary, root, acl=acl) as peer:
                inside = peer.workspace / "项目 甲" / "文档.txt"
                outside = root / "workspace 乙" / "文档.txt"
                for file, text in [(inside, "IN-SCOPE-802"), (outside, "OUT-OF-SCOPE-901")]:
                    file.parent.mkdir()
                    file.write_text(text, encoding="utf-8")
                requested = str(outside)
                if case == "allowed":
                    requested = str(inside)
                elif case == "link":
                    link = peer.workspace / "外部 link"
                    link.symlink_to(outside.parent, target_is_directory=True)
                    requested = str(link / outside.name)
                elif case == "relative":
                    requested = os.path.relpath(outside, peer.workspace)
                tool = "write" if case == "write" else "read"
                args = dict(file_path=requested)
                if tool == "write":
                    args["content"] = "modified"
                server.steps.append((tool, args))
                sid = peer.rpc("session/new", dict(cwd=str(peer.workspace), mcpServers=[]))["result"]["sessionId"]
                assert "result" in peer.rpc("session/set_mode", dict(sessionId=sid, modeId="yolo"))
                response = peer.rpc("session/prompt", dict(sessionId=sid, prompt=[dict(type="text", text="test workspace")]))
                assert response["result"]["stopReason"] == "end_turn"
                assert len(server.parents) == 2
                results = [m for m in json.loads(server.parents[-1])["messages"] if m["role"] == "tool"]
                assert len(results) == 1
                actual = results[0]["content"]
                assert "OUT-OF-SCOPE-901" not in actual
                assert outside.read_text(encoding="utf-8") == "OUT-OF-SCOPE-901"
                if case == "allowed":
                    assert "IN-SCOPE-802" in actual, actual
                else:
                    expected = "symlink_boundary_escape" if case == "link" else "workspace_boundary_escape"
                    assert f"reason={expected}; arguments_changed=false; execution_started=false." in actual, actual
                print("PASS", case)
        finally:
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Assertions required")
    for case in ("allowed", "absolute", "relative", "link", "write"):
        check(Path(sys.argv[1]).resolve(strict=True), case)
