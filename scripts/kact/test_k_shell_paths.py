"""Replay Desktop-style shell requests with an isolated HOME and minimal PATH."""
import os
from pathlib import Path
import shlex
import tempfile
import threading
import unittest
from unittest.mock import patch

from session_contracts import Peer
from tool_contracts import Playback, Spec, ThreadingHTTPServer, execute, send


@unittest.skipUnless(os.name == "posix" and os.environ.get("ASTER_K_PAIR"), "requires POSIX ACP")
class ShellPaths(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="Aster 工具 ")
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name).resolve()
        server = self.server = ThreadingHTTPServer(("127.0.0.1", 0), Playback)
        server.debug = False
        self.addCleanup(server.server_close)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.shutdown)
        binary = Path(os.environ["ASTER_K_PAIR"]).resolve() / "aster-acp"
        acl = ('default_model="unused/disabled"\nproviders "unused" { api_key="synthetic" '
               f'base_url="http://127.0.0.1:{server.server_port}/v1" models "disabled" {{}} }}\n'
               'memory { llm_extraction=false }\n')
        with patch.dict(os.environ, PATH="/usr/bin:/bin:/usr/sbin:/sbin"):
            self.peer = self.enterContext(Peer(binary, root, flags=["--always-approve"], acl=acl))

    def check_shell(self, name, command, **kwargs):
        # Inherit --always-approve. The generic replay helper requests default posture for new sessions.
        sid = self.peer.rpc("session/new", dict(cwd=str(self.peer.workspace), mcpServers=[]))["result"]["sessionId"]
        row = execute(self.peer, self.server, Spec(name, "bash", {"command": command}, **kwargs), True, sid=sid)
        self.assertTrue(row["ok"], row)

    def test_inline_review_is_never_remembered(self):
        sid = self.peer.rpc("session/new", dict(cwd=str(self.peer.workspace), mcpServers=[]))["result"]["sessionId"]
        marker = self.peer.workspace / "consent"
        meta = {"permissionPosture": "yolo"}
        command = """python3 -c 'open("consent","a").write("x")'"""
        for choice in ("allow-once", "reject-once", "allow-always"):
            ordinary = Spec("ordinary", "bash", {"command": "echo ready"}, required=("ready",))
            row = execute(self.peer, self.server, ordinary, True, sid=sid, meta=meta)
            self.assertTrue(row["ok"], row)
            self.server.active = Spec(choice, "bash", {"command": command})
            self.server.sent, self.server.outputs = 0, []
            self.peer.request += 1
            send(self.peer, dict(method="session/prompt", id=self.peer.request, params=dict(
                sessionId=sid, prompt=[dict(type="text", text=f"invoke {choice}")], _meta=meta)))
            reviews = 0
            while True:
                packet = self.peer.messages.get(timeout=30)
                if packet.get("method") == "session/request_permission":
                    reviews += 1
                    params = packet["params"]
                    self.assertTrue(params["_meta"]["aster/explicitReview"])
                    self.assertEqual(params["toolCall"]["rawInput"]["command"], command)
                    self.assertEqual([o["optionId"] for o in params["options"]
                                      if o["kind"].startswith("allow")], ["allow-once"])
                    send(self.peer, dict(id=packet["id"], result={"outcome": {
                        "outcome": "selected", "optionId": choice}}))
                elif packet.get("id") == self.peer.request:
                    self.assertEqual(packet["result"]["stopReason"], "end_turn")
                    break
            self.assertEqual(reviews, 1)
            self.assertEqual(marker.read_bytes(), b"x")

    def test_gui_path(self):
        tool = self.peer.root / "home" / ".local" / "bin" / "aster-path-fixture"
        tool.parent.mkdir(parents=True, exist_ok=True)
        tool.write_text("#!/bin/sh\necho resolved-user-bin\n", encoding="utf-8")
        tool.chmod(0o700)
        self.check_shell("path", tool.name, required=("resolved-user-bin",))

    def test_find_quoted_globs(self):
        self.check_shell("find", r"find sample -type f \( -name '*.png' -o -name '*.jpg' \)",
                         files={"photo.png": "", "other.txt": ""}, required=("sample/photo.png",),
                         excluded=("other.txt",))

    def test_refusal_offers_manual_deletion(self):
        target = self.peer.workspace / "sample" / "archives"
        self.check_shell("remove", "rm -rf " + shlex.quote(str(target)),
                         files={"archives/keep.txt": "keep"}, success=False,
                         required=("catastrophic_operation", "Trash", "manually"))

    def test_file_and_shell_share_explicit_grants(self):
        folder = self.peer.root / "额外 文件"
        folder.mkdir()
        target = folder / "one.txt"
        target.write_text("outside-marker\n", encoding="utf-8")
        for tool, args in [("read", {"file_path": str(target)}),
                           ("bash", {"command": "cat " + shlex.quote(str(target))})]:
            sid = self.peer.rpc("session/new", dict(cwd=str(self.peer.workspace), mcpServers=[]))["result"]["sessionId"]
            for i, grant in enumerate((False, True, False)):
                with self.subTest(tool=tool, turn=i):
                    meta = {"permissionPosture": "yolo"}
                    if grant:
                        meta["aster/additionalDirectories"] = [str(folder)]
                    spec = Spec(f"{tool}{i}", tool, args, success=grant)
                    row = execute(self.peer, self.server, spec, True, sid=sid, meta=meta)
                    self.assertTrue(row["ok"], row)
                    self.assertIn("outside-marker" if grant else "workspace_boundary_escape",
                                  self.server.outputs[-1])
