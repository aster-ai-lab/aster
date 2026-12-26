"""Exercise workspace boundaries and projection replay through a local K ACP."""
from contextlib import contextmanager
from http.server import ThreadingHTTPServer
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile
import threading

sys.path.insert(0, str(Path("docs/evidence/code/2026-12-25-scope-tree-hardening").resolve()))
from fork import Peer, Provider


@contextmanager
def fixture(binary):
    with ThreadingHTTPServer(("127.0.0.1", 0), Provider) as server, tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        server.children = []
        server.background = False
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
            with Peer(binary, root, acl=acl) as peer:
                def invoke(*steps):
                    server.parents = []
                    server.steps = steps
                    sid = peer.rpc("session/new", dict(cwd=str(peer.workspace), mcpServers=[]))["result"]["sessionId"]
                    assert "result" in peer.rpc("session/set_mode", dict(sessionId=sid, modeId="yolo"))
                    response = peer.rpc("session/prompt", dict(sessionId=sid, prompt=[dict(type="text", text="Test local workspace")]))
                    assert response["result"]["stopReason"] == "end_turn", response
                    assert len(server.parents) == len(steps) + 1, len(server.parents)
                    responses = []
                    for frame in server.parents[1:]:
                        results = [m["content"] for m in json.loads(frame)["messages"] if m["role"] == "tool"]
                        responses.append(results[-1])
                    return responses
                yield peer.workspace, invoke
        finally:
            server.shutdown()
            thread.join()


def boundary(workspace, invoke):
    inside = workspace / "项目 甲" / "文档.txt"
    outside = workspace.parent / "workspace 乙" / "文档.txt"
    for file in (inside, outside):
        file.parent.mkdir()
    outside.write_bytes(b"OUT-OF-SCOPE-901\n")
    (outside.parent / "private-outside.txt").write_bytes(b"private\n")
    link = workspace / "外部 link"
    link.symlink_to(outside.parent, target_is_directory=True)
    for case, path in [
        ("allowed", inside), ("absolute", outside),
        ("relative", Path(os.path.relpath(outside, workspace))),
        ("link", link / outside.name),
    ]:
        args = {
            "ls": dict(path=str(path.parent)),
            "search": dict(path=str(path.parent), mode="grep", query="SCOPE"),
            "read": dict(file_path=str(path)),
            "write": dict(file_path=str(path), content="modified\n"),
            "edit": dict(file_path=str(path), old_string="IN-SCOPE-802", new_string="modified"),
            "patch": dict(file_path=str(path), diff="@@ -1,1 +1,1 @@\n-IN-SCOPE-802\n+modified\n"),
        }
        for name, params in args.items():
            inside.write_bytes(b"IN-SCOPE-802\n")
            result, = invoke((name, params))
            assert "OUT-OF-SCOPE-901" not in result and "private-outside" not in result
            assert outside.read_bytes() == b"OUT-OF-SCOPE-901\n"
            modified = case == "allowed" and name in {"write", "edit", "patch"}
            expected = b"modified\n" if modified else b"IN-SCOPE-802\n"
            assert inside.read_bytes() == expected, (name, case, result[:300])
            if case == "allowed":
                if not modified:
                    assert (inside.name if name == "ls" else "IN-SCOPE-802") in result, (name, result[:300])
            else:
                reason = "symlink_boundary_escape" if case == "link" else "workspace_boundary_escape"
                assert f"reason={reason}; arguments_changed=false; execution_started=false." in result, (name, case, result[:300])
            print("PASS", case, name)


def directory_checks(workspace, invoke):
    folder = workspace / "local 目录"
    folder.mkdir()
    (folder / "note.txt").write_bytes(b"test-only-local-content")
    alias = workspace / "linked"
    alias.symlink_to(folder, target_is_directory=True)
    for path in (folder.name, alias.name, "."):
        listing, = invoke(("ls", dict(path=path)))
        assert ("local 目录" if path == "." else "note.txt") in listing, (path, listing[:200])
        print("PASS listing", path)
        for mode, query in (("grep", "test-only-local-content"), ("glob", "**/*.txt")):
            result, = invoke(("search", dict(mode=mode, path=path, query=query)))
            assert "note.txt" in result, (path, mode, result[:200])
            print("PASS", mode, path)
    for mode in ("glob", "bm25", "hybrid", "semantic"):
        result, = invoke(("search", dict(mode=mode, path="../outside", query="forbidden")))
        assert "reason=workspace_boundary_escape" in result and "execution_started=false" in result, (mode, result[:200])
        print("PASS denied scope", mode)


def replay(workspace, invoke):
    text = "".join(f"build step {i:04d} normal output, padding-padding-padding-padding\n" for i in range(900))
    text = text.replace("step 0450 normal output", "step 0450 ERROR sentinel_xyz")
    (workspace / "build.txt").write_text(text, encoding="utf-8")
    uri = "aster://tool-output/bash/" + hashlib.sha256(text.encode()).hexdigest()
    filtered, plain, _, search, read = invoke(
        ("bash", dict(command="cat build.txt", intent="ERROR sentinel_xyz")),
        ("bash", dict(command="cat build.txt")),
        ("write", dict(file_path="next.txt", content="finished")),
        ("search", dict(path=uri, mode="grep", query="sentinel_xyz")),
        ("read", dict(file_path=uri, offset=450, limit=2)),
    )
    assert (workspace / "next.txt").read_bytes() == b"finished"
    assert "sentinel_xyz" in filtered and len(filtered) != len(plain), (len(filtered), len(plain), filtered[:150])
    import re
    addresses = [re.findall(r'aster://tool-output/bash/[a-zA-Z0-9_-]+', view) for view in (filtered, plain)]
    assert addresses[0] and addresses[0] == addresses[1], (addresses, filtered[-120:], plain[-120:])
    assert addresses[0] == [uri], addresses
    assert "0450 ERROR sentinel_xyz" in search and "0450 ERROR sentinel_xyz" in read, (search[:200], read[:200])
    print("PASS replay and write", len(filtered), len(plain), addresses[0][0])


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Assertions required")
    with fixture(Path(sys.argv[1]).resolve(strict=True)) as (workspace, invoke):
        for check in sys.argv[2:] or ["boundary", "replay", "directory"]:
            {"boundary": boundary, "replay": replay, "directory": directory_checks}[check](workspace, invoke)
