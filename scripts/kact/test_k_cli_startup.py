"""Inspect real K CLI launches, model requests and local session persistence."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest

import replay
from toolchain import EXE


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires the K pair")
class Startup(unittest.TestCase):
    def setUp(self):
        self.binary = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True) / ("aster" + EXE)
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="Aster 启动 "))).resolve()
        self.cwd = self.home / "work 项目"
        self.cwd.mkdir()
        self.model = self.enterContext(replay.ThreadingHTTPServer(("127.0.0.1", 0), replay.Model))
        self.model.requests = []
        thread = threading.Thread(target=self.model.serve_forever)
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(self.model.shutdown)
        self.env = replay.test_environment(self.home, self.model.server_port)

    def cli(self, *args, status=0):
        result = subprocess.run([self.binary, "--no-auto-update", *args], cwd=self.cwd, env=self.env,
                                stdin=subprocess.DEVNULL, capture_output=True, timeout=60)
        self.assertEqual(result.returncode, status, (args, result.stdout[:250], result.stderr[:250]))
        return result

    def test_disable_web_search_is_scoped_to_one_launch(self):
        def tools(*args):
            self.model.requests.clear()
            self.cli(*args, "-p", "Show available tools")
            [request] = [r for r in self.model.requests if r.get("stream")]
            return {tool["function"]["name"] for tool in request["tools"]}

        enabled = tools()
        self.assertTrue({"web_search", "web_fetch", "download"} <= enabled, enabled)
        self.assertEqual(tools("--disable-web-search"), enabled - {"web_search", "web_fetch"})
        self.assertEqual(tools(), enabled)
        self.cli("--disable-web-search", "--disable-web-search", "-p", "duplicate", status=2)
