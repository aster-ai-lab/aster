"""Exercise launcher-owned native publication bindings, without a model."""
import argparse
import contextlib
import json
import os
from pathlib import Path
import queue
import subprocess
import tempfile
import threading
import unittest

from live_features import plugin_fixture


class Publication(unittest.TestCase):
    def setUp(self):
        self.local = tempfile.TemporaryDirectory(prefix="release-selection-")
        self.addCleanup(self.local.cleanup)
        self.root = Path(self.local.name).resolve()
        self.workspace = self.root / "work"
        self.workspace.mkdir()
        self.flags = plugin_fixture(self.root, self.publisher)
        self.cursor = json.loads((self.root / "cursor.json").read_text())
        self.package = next((self.root / "installed/packages").iterdir())
        self.label = self.package / "g/1/tool/lookup_release_label/label.txt"
        self.config = self.root / "fixture.acl"
        self.config.write_text('default_model="unused/disabled"\nproviders "unused" {'
                               ' api_key="synthetic" base_url="http://127.0.0.1:9/v1" models "disabled" {} }\n')
        self.env = dict(HOME=str(self.root), USERPROFILE=str(self.root), PATH=os.environ["PATH"],
                        ASTER_DISABLE_CODEX_ACCOUNT="1", ASTER_DISABLE_GROK_ACCOUNT="1", ASTER_DISABLE_CURSOR_ACCOUNT="1")

    def rpc(self, method, params):
        self.request += 1
        self.proc.stdin.write(json.dumps(dict(jsonrpc="2.0", id=self.request, method=method, params=params)) + "\n")
        self.proc.stdin.flush()
        for _ in range(80):
            packet = self.messages.get(timeout=15)
            if packet.get("id") == self.request:
                return packet
        self.fail("unmatched response")

    def open(self):
        self.proc = subprocess.Popen([self.binary, "--cwd", self.workspace, "--config", self.config, *self.flags],
                                     env=self.env, cwd=self.root, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, text=True)
        self.addCleanup(self.close)
        self.messages = queue.Queue()
        self.reader = threading.Thread(target=lambda: [self.messages.put(json.loads(line)) for line in self.proc.stdout],
                                       daemon=True)
        self.reader.start()
        self.request = 0

    def close(self):
        with contextlib.suppress(BrokenPipeError):
            self.proc.stdin.close()
        try:
            self.proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait(timeout=5)
            self.fail("ACP refused to exit")
        finally:
            self.reader.join(timeout=3)
            self.proc.stdout.close()
            self.proc.stderr.close()

    def init(self):
        self.open()
        self.assertIn("result", self.rpc("initialize", dict(protocolVersion=1, clientCapabilities={})))

    def admitted(self, **meta):
        result = self.rpc("session/new", dict(cwd=str(self.workspace), mcpServers=[], _meta=meta))
        return bool(result.get("result", {}).get("sessionId"))

    def test_binding_and_lease(self):
        self.init()
        self.assertFalse(self.admitted())
        self.assertFalse(self.admitted(asterPluginSelection={**self.cursor, "generation": 99}))
        self.assertFalse(self.admitted(asterPluginSelection={**self.cursor, "extra": True}))
        self.assertFalse(self.admitted(asterPluginSelection=self.cursor, asterTools=[{"id": "unselected"}]))
        self.assertFalse((self.workspace / ".aster").exists())
        self.assertTrue(self.admitted(asterPluginSelection=self.cursor))
        if os.name == "posix":
            import fcntl
            with (self.package / "leases/1.lock").open("rb") as guard:
                with self.assertRaises(BlockingIOError):
                    fcntl.flock(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)

    def test_rebound_directory(self):
        self.init()
        self.workspace.rename(self.root / "old")
        self.workspace.mkdir()
        self.assertFalse(self.admitted(asterPluginSelection=self.cursor))
        self.assertFalse((self.workspace / ".aster").exists())

    def test_unpublished(self):
        self.init()
        path = self.root / "installed/selections/studio-installed-plugins/snapshot.json"
        body = json.loads(path.read_text())
        body["published"] = False
        path.write_text(json.dumps(body))
        self.assertFalse(self.admitted(asterPluginSelection=self.cursor))
        self.assertFalse((self.workspace / ".aster").exists())

    def test_modified_auxiliary_payload(self):
        self.label.write_text("unexpected\n")
        self.open()
        self.assertNotEqual(self.proc.wait(timeout=10), 0)

    def test_symlink_auxiliary_payload(self):
        outside = self.root / "external"
        self.label.rename(outside)
        self.label.symlink_to(outside)
        self.open()
        self.assertNotEqual(self.proc.wait(timeout=10), 0)

    def test_modified_manifest(self):
        path = self.package / "snapshot.json"
        body = json.loads(path.read_text())
        body["surfaces"][0]["entry"] = "label.txt"
        path.write_text(json.dumps(body))
        self.open()
        self.assertNotEqual(self.proc.wait(timeout=10), 0)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--publisher", type=Path, required=True)
    args = parser.parse_args()
    Publication.publisher = args.publisher.resolve(strict=True)
    Publication.binary = args.candidate.resolve(strict=True)
    unittest.main(argv=["plugin_contracts", "-v"])
