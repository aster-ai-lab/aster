"""Prevent internal libraries from silently returning to remote releases."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import tomllib
import unittest


ROOT = Path(__file__).resolve().parents[1]


class WorkspaceDependenciesTest(unittest.TestCase):
    def test_k_backend_is_not_shadowed_by_default_rust_build(self):
        workspace = tomllib.loads((ROOT / "Cargo.toml").read_text())["workspace"]
        self.assertIn("apps/aster", workspace["default-members"])
        for member in ("crates/code/acp", "crates/code/core"):
            self.assertIn(member, workspace["members"])
            self.assertNotIn(member, workspace["default-members"])
            directory = ROOT / member
            # The shared notes writer remains a source dependency.
            shared = {"connector_notes.rs"} if directory.name == "acp" else set()
            self.assertEqual({p.name for p in (directory / "src").glob("*")}, shared)
            manifest = tomllib.loads((directory / "Cargo.toml").read_text())
            reference = ROOT / "crates/rust-reference" / directory.name / "src"
            self.assertEqual((directory / manifest["lib"]["path"]).resolve(strict=True), reference / "lib.rs")
            if directory.name == "acp":
                self.assertEqual((directory / manifest["bin"][0]["path"]).resolve(strict=True),
                                 reference / "bin/aster-acp.rs")
        graph = subprocess.check_output(
            ["cargo", "tree", "--locked", "--edges", "normal,build",
             "--prefix", "none", "--format", "{p}"], cwd=ROOT, text=True,
        )
        names = {line.split()[0] for line in graph.splitlines() if line.strip()}
        self.assertIn("aster", names)
        self.assertTrue({"aster-core", "aster-acp"}.isdisjoint(names))

    def test_koffice_integration_replaces_legacy_office(self):
        workspace = json.loads((ROOT / "package.json").read_text())
        self.assertNotIn("packages/office", workspace.get("workspaces", []))
        self.assertFalse((ROOT / "packages/office").exists(), "legacy packages/office should be removed")
        self.assertFalse((ROOT / "crates/office").exists(), "legacy crates/office should be removed")
        for path in [
            "scripts/build-koffice.py",
            "scripts/koffice_bridge.c",
            "k/apps/aster-desktop/koffice.k",
            "packages/ce/dist/js/basecoat.js",
        ]:
            self.assertTrue((ROOT / path).is_file(), path)
        if (ROOT / "apps/desktop/apps").is_dir():
            self.assertTrue((ROOT / "apps/desktop/apps/web/src/api/koffice.ts").is_file(),
                            "apps/desktop/apps/web/src/api/koffice.ts")
        for path in [
            "plugin-v3-package/package/tools/echo",
            "plugin-v3/package/tools/convert/bin/convert",
        ]:
            self.assertTrue(os.access(ROOT / "crates/use/extension/fixtures/packages" / path, os.X_OK))

    def test_studio_is_independent(self):
        modules = (ROOT / ".gitmodules").read_text()
        self.assertNotIn("apps/studio", modules)
        self.assertNotIn("aster-ai-lab/studio.git", modules)
        self.assertFalse(subprocess.check_output(
            ["git", "ls-files", "--", "apps/studio"], cwd=ROOT))
        for workflow in (ROOT / ".github/workflows").glob("*.yml"):
            text = workflow.read_text()
            self.assertNotIn("checkout-studio", text, workflow)
            self.assertNotIn("STUDIO_READ_TOKEN", text, workflow)
            self.assertNotIn("apps/studio", text, workflow)

    def test_packages_have_no_external_sources(self):
        base = ROOT / "packages"
        for directory, dirs, files in os.walk(base):
            dirs[:] = [name for name in dirs if name not in {"node_modules", "dist", "target", ".git"}]
            for name in dirs + files:
                path = Path(directory) / name
                if path.is_symlink():
                    self.assertTrue(path.resolve().is_relative_to(ROOT), str(path))
                    self.assertTrue(path.exists(), str(path))

    def test_internal_dependencies_are_local_and_unpublishable(self):
        output = subprocess.check_output([
            "cargo", "metadata", "--locked", "--offline", "--no-deps",
            "--format-version", "1",
        ], cwd=ROOT)
        metadata = json.loads(output)
        names = {package["name"] for package in metadata["packages"]}
        self.assertTrue({"aster", "aster-acp"} <= names)
        self.assertNotIn("aster-dream", names)
        self.assertFalse([name for name in names if name.startswith("aster-studio")])
        for package in metadata["packages"]:
            self.assertEqual(package["publish"], [], package["name"])
            for dependency in package["dependencies"]:
                if dependency["name"].startswith("aster-"):
                    self.assertIsNone(dependency["source"], dependency["name"])
                    # Backend crates were migrated to kense/platform/migrated
                    # and reached through crates/* symlinks. The gate still
                    # requires local sources (never crates.io), but the
                    # resolved path may now live in kense.
                    raw_path = dependency.get("path")
                    if raw_path is not None:
                        resolved = Path(raw_path).resolve()
                        self.assertTrue(
                            resolved.is_relative_to(ROOT)
                            or resolved.is_relative_to(ROOT.parent / "kense" / "platform" / "migrated"),
                            dependency["name"],
                        )
        lock = tomllib.loads((ROOT / "Cargo.lock").read_text(encoding="utf-8"))
        for package in lock["package"]:
            if package["name"].startswith("aster-"):
                self.assertNotIn("source", package, package["name"])


if __name__ == "__main__":
    unittest.main()
