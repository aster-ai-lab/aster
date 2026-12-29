"""Exercise the desktop K companion staging contract without a platform SDK."""

from contextlib import ExitStack
import importlib.util
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[2]
BUILDER = ROOT / "scripts/build-desktop-acp.py"
SPEC = importlib.util.spec_from_file_location("desktop_acp", BUILDER)
desktop = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(desktop)

import candidate
import cli_pair
import desktop as probe
import stage_cli


class DesktopEntrypoints(unittest.TestCase):
    def test_production_recipes_do_not_build_or_reuse_rust_acp(self):
        names = ["scripts/build-desktop-" + name for name in (
            "macos.sh", "intel.sh", "windows.ps1", "windows-cross.sh", "linux.sh", "kylin.sh")]
        for name in names + [".kact/desktop-release.yml", ".github/workflows/cross-build.yml"]:
            with self.subTest(recipe=name):
                script = (ROOT / name).read_text("utf-8")
                self.assertNotIn("-p aster-acp", script)
                self.assertNotIn("target/release/aster-acp", script)
                if name in names:
                    self.assertIn("build-desktop-acp.py", script)

    def test_desktop_packages_include_the_pure_k_host(self):
        for name in ("scripts/build-desktop-macos.sh", "scripts/build-desktop-windows.ps1", "apps/work/scripts/build-macos.sh", "apps/work/scripts/build-windows.ps1"):
            path = ROOT / name
            if name.startswith("apps/") and not path.is_file():
                continue
            with self.subTest(recipe=name):
                script = path.read_text("utf-8")
                self.assertIn("aster-desktop-host", script)

    def test_tauri_shell_requires_the_pure_k_host(self):
        for name in ("apps/desktop/apps/desktop/src-tauri/src/core.rs", "apps/work/apps/desktop/src-tauri/src/core.rs"):
            path = ROOT / name
            if not path.is_file():
                continue
            with self.subTest(path=name):
                source = path.read_text("utf-8")
                self.assertIn("pure K Desktop Host is required", source)


class DesktopCompanion(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="K 桌面 ")))
        self.file = self.root / "app.k"
        self.file.write_text("test", encoding="utf-8")
        self.platform = "win32-arm64"
        self.folder = self.root / "desktop-acp" / self.platform
        self.folder.mkdir(parents=True)
        self.binary = self.folder / "aster-acp.exe"
        self.notices = b"\0".join((ROOT / name).read_bytes() for name in candidate.notice_inputs())
        for module in (cli_pair, stage_cli):
            stack.enter_context(patch.object(module, "ROOT", self.root))
            stack.enter_context(patch.object(module, "client_inputs", side_effect=lambda _: ({"app.k"}, [])))
            stack.enter_context(patch.object(module, "source_identity", return_value=({}, "k-inputs")))
        stack.enter_context(patch.object(cli_pair, "install", return_value=self.file))
        stack.enter_context(patch.object(cli_pair, "compiler_for", return_value=self.file))
        stack.enter_context(patch.object(cli_pair, "TARGET", "darwin-arm64"))
        stack.enter_context(patch.object(cli_pair, "output", return_value="host: aarch64-apple-darwin"))
        stack.enter_context(patch.object(desktop, "TARGET", "darwin-arm64"))

    def compile_fixture(self, directory, cross, *, pair_inputs):
        self.assertEqual(cross, None if self.platform == "darwin-arm64" else self.platform)
        self.assertTrue(pair_inputs.bundled)
        self.assertEqual(directory, self.folder)
        self.binary.write_bytes(pair_inputs.stamp().encode() + self.notices)
        return self.binary, {"build_id": pair_inputs.stamp()}

    def build(self):
        with patch.object(desktop, "build", side_effect=self.compile_fixture):
            desktop.build_companion(self.folder, self.platform)

    def test_verify_cross_platform_input_and_binary_hash(self):
        self.build()
        identity = desktop.verify(self.folder, self.platform)
        self.assertTrue(identity.endswith(":aarch64-pc-windows-msvc"))
        with self.assertRaisesRegex(ValueError, "provenance"):
            desktop.verify(self.folder, "win32-x64")
        self.binary.write_bytes(self.binary.read_bytes() + b"\0")
        with self.assertRaisesRegex(ValueError, "Changed desktop ACP"):
            desktop.verify(self.folder, self.platform)

    def test_native_and_foreign_desktop_target_selection(self):
        for system in ("darwin", "win32", "linux"):
            for arch in ("x64", "arm64"):
                self.platform = f"{system}-{arch}"
                with self.subTest(target=self.platform):
                    self.folder = self.root / "desktop-acp" / self.platform
                    self.binary = self.folder / ("aster-acp.exe" if system == "win32" else "aster-acp")
                    self.build()
                    stamp = desktop.verify(self.folder, self.platform)
                    self.assertTrue(stamp.endswith(":" + desktop.TARGETS[self.platform]))

    def test_rejects_source_drift_between_compile_and_package(self):
        self.build()
        self.file.write_text("changed", encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "Changed pair inputs"):
            desktop.verify(self.folder, self.platform)

    def test_same_pair_format_cannot_substitute_k_for_rust(self):
        self.build()
        legacy = "aster-cli-pair-v1:" + "0" * 40 + ":aarch64-apple-darwin"
        with patch.object(probe, "output", return_value=legacy) as command:
            with self.assertRaisesRegex(ValueError, "K executable"):
                probe.rust_baseline(self.binary, desktop.sha(self.binary))
            with self.assertRaisesRegex(ValueError, "separately pinned"):
                probe.rust_baseline(self.file, desktop.sha(self.binary))
            command.assert_not_called()
            self.assertEqual(probe.rust_baseline(self.file, desktop.sha(self.file)), self.file)

    def test_rejects_missing_embedded_stamp_or_notice_even_with_fresh_hash(self):
        self.build()
        manifest = self.folder / "agent.json"
        info = desktop.read(manifest)
        for payload, err in ((self.notices, "build identity"), (info["build_id"].encode(), "third-party notice")):
            with self.subTest(reason=err):
                self.binary.write_bytes(payload)
                info.update(sha256=desktop.sha(self.binary))
                desktop.dump(manifest, info)
                with self.assertRaisesRegex(ValueError, err):
                    desktop.verify(self.folder, self.platform)

    def test_rejects_external_embedding_and_rust_receipts(self):
        self.build()
        manifest = self.folder / "agent.json"
        info = desktop.read(manifest)
        desktop.dump(manifest, {**info, "agent": "Rust"})
        with self.assertRaisesRegex(ValueError, "provenance"):
            desktop.verify(self.folder, self.platform)
        desktop.dump(manifest, info)
        cfg = self.folder / "cli-input.json"
        desktop.dump(cfg, {**desktop.read(cfg), "bundled_embedding": False})
        with self.assertRaisesRegex(ValueError, "bundled embeddings"):
            desktop.verify(self.folder, self.platform)
        with patch.object(sys, "argv", [str(BUILDER), self.platform, "--pair", str(self.folder)]):
            with self.assertRaisesRegex(ValueError, "bundled embeddings"):
                desktop.main()


if __name__ == "__main__":
    unittest.main()
