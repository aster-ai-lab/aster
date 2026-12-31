"""Replay Desktop-style shell requests with an isolated HOME and minimal PATH."""
import os
from pathlib import Path
import shlex
import tempfile
import threading
import unittest
from unittest.mock import patch

from session_contracts import Peer
from tool_contracts import Playback, Spec, ThreadingHTTPServer, execute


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
        row = execute(self.peer, self.server, Spec(name, "bash", {"command": command}, **kwargs), True)
        self.assertTrue(row["ok"], row)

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
