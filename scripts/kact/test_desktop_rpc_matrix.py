#!/usr/bin/env python3
"""Guard the desktop protocol against silent K Host method gaps."""

import importlib.util
from pathlib import Path
import unittest

SPEC = importlib.util.spec_from_file_location(
    "desktop_rpc_matrix", Path(__file__).with_name("desktop_rpc_matrix.py")
)
matrix = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(matrix)


ROOT = Path(__file__).resolve().parents[2]


class DesktopRpcMatrix(unittest.TestCase):
    def test_every_protocol_method_is_classified(self):
        if not matrix.PROTOCOL.is_file():
            self.skipTest("apps/desktop submodule is not checked out")
        report = matrix.check_source()
        self.assertEqual(report["missing"], [])
        self.assertGreaterEqual(report["methods"], 90)
        self.assertEqual(
            report["implemented"] + report["status"] + report["unsupported"],
            report["methods"],
        )

    def test_host_no_longer_returns_unknown_rpc_method(self):
        source = (ROOT / "k/apps/aster-desktop/websocket.k").read_text("utf-8")
        self.assertNotIn("Unknown RPC method", source)
        self.assertIn("unsupported_method", source)

    def test_capability_ads_match_unimplemented_fork(self):
        source = (ROOT / "k/apps/aster-desktop/harnesses.k").read_text("utf-8")
        self.assertIn('\\"fork\\":{\\"whole\\":", fork, ",\\"atTurn\\":false}', source)
        self.assertIn('\\"sideQuestion\\":false', source)
        self.assertIn('let resume = id == "aster" || id == "claude" || id == "codex";', source)
        self.assertIn('let listed = id == "aster" || id == "claude" || id == "codex";', source)
        self.assertIn(',\\"listSessions\\":', source)
        host = (ROOT / "k/apps/aster-desktop/websocket.k").read_text("utf-8")
        self.assertIn('method == "workspace.openExternal"', host)
        self.assertIn('method == "voice.transcribe"', host)
        self.assertIn('method == "app.notify"', host)
        self.assertIn('method == "remote.set"', host)

    def test_tauri_shells_do_not_link_aster_core(self):
        manifest = ROOT / "apps/desktop/apps/desktop/src-tauri/Cargo.toml"
        if not manifest.is_file():
            self.skipTest("apps/desktop submodule is not checked out")
        source = manifest.read_text("utf-8")
        self.assertNotIn("aster-core", source, manifest)
        for path in (ROOT / "apps/desktop/apps/desktop/src-tauri/src").glob("*.rs"):
            self.assertNotIn("aster_core", path.read_text("utf-8"), path)


if __name__ == "__main__":
    unittest.main()
