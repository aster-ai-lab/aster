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

    def test_root_installer_applies_office_runtime_patches(self):
        office = json.loads((ROOT / "packages/office/package.json").read_text())
        workspace = json.loads((ROOT / "package.json").read_text())
        patches = office["patchedDependencies"]
        self.assertIn("@embedpdf/snippet@2.14.3", patches)
        view = f"prosemirror-view@{office['overrides']['prosemirror-view']}"
        self.assertIn(view, patches)
        required = {
            "@embedpdf/snippet@2.14.3": patches["@embedpdf/snippet@2.14.3"],
            view: patches[view],
        }
        required.update({
            f"{name}@{version}": patches[f"{name}@{version}"]
            for name, version in office["dependencies"].items()
            if f"{name}@{version}" in patches
        })
        for name, patch in required.items():
            expected = f"packages/office/{patch}"
            self.assertEqual(workspace["patchedDependencies"][name], expected, name)
            self.assertTrue((ROOT / expected).is_file(), name)

    def test_products_share_one_flow_engine(self):
        metadata = json.loads(subprocess.check_output([
            "cargo", "metadata", "--locked", "--offline", "--no-deps",
            "--format-version", "1",
        ], cwd=ROOT))
        engines = [package for package in metadata["packages"]
                   if any(target["name"] == "aster_flow" for target in package["targets"])]
        self.assertEqual(len(engines), 1, [package["manifest_path"] for package in engines])
        engine = engines[0]
        self.assertEqual(engine["name"], "aster-flow")
        self.assertEqual(Path(engine["manifest_path"]), ROOT / "crates/flow/Cargo.toml")
        core = next(package for package in metadata["packages"] if package["name"] == "aster-core")
        core_deps = [dependency for dependency in core["dependencies"]
                     if dependency["name"] == engine["name"]]
        if core_deps:
            self.assertEqual(len(core_deps), 1, "aster-core")
            self.assertEqual(Path(core_deps[0]["path"]), ROOT / "crates/flow", "aster-core")

    def test_office_sources_and_executable_fixtures_are_present(self):
        for path in [
            "packages/office/src/core.ts",
            "packages/office/generated/office-kernel.wasm",
            "packages/ce/dist/js/basecoat.js",
        ]:
            self.assertTrue((ROOT / path).is_file(), path)
        for path in [
            "plugin-v3-package/package/tools/echo",
            "plugin-v3/package/tools/convert/bin/convert",
        ]:
            self.assertTrue(os.access(ROOT / "crates/use/extension/fixtures/packages" / path, os.X_OK))

    def test_office_kernel_rebuilds_from_the_workspace(self):
        package = (ROOT / "packages/office/package.json").read_text(encoding="utf-8")
        script = (ROOT / "packages/office/scripts/build-office-kernel.sh").read_text(encoding="utf-8")
        self.assertIn('"build": "bash scripts/build-office-kernel.sh && rslib"', package)
        self.assertIn("--locked", script)
        self.assertIn("--package aster-office-web-kernel", script)
        self.assertIn("OFFICE_KERNEL_REQUIRED", script)
        self.assertIn("generated/office-kernel.wasm", script)
        self.assertNotIn("apps/work", script)

    @unittest.skipIf(os.name == "nt", "This probe uses POSIX shell tool shims")
    def test_office_packaging_requires_wasm_toolchain_even_with_a_cached_kernel(self):
        script = Path("packages/office/scripts/build-office-kernel.sh")
        with tempfile.TemporaryDirectory(prefix="office-kernel-") as directory:
            root = Path(directory)
            (root / script).parent.mkdir(parents=True)
            (root / script).write_bytes((ROOT / script).read_bytes())
            (root / "crates/office").mkdir(parents=True)
            kernel = root / "packages/office/generated/office-kernel.wasm"
            kernel.parent.mkdir()
            kernel.write_bytes(b"cached kernel fixture")
            rustup = root / "rustup"
            rustup.write_text("#!/bin/sh\nprintf '%s\\n' aarch64-apple-darwin\n", encoding="utf-8")
            rustup.chmod(0o755)
            result = subprocess.run(
                ["bash", str(root / script)], cwd=root,
                env={**os.environ, "PATH": str(root) + os.pathsep + os.defpath,
                     "OFFICE_KERNEL_REQUIRED": "1"},
                text=True, encoding="utf-8", capture_output=True, timeout=10,
            )
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertIn("Missing Rust target wasm32-unknown-unknown", result.stderr)
            self.assertEqual(kernel.read_bytes(), b"cached kernel fixture")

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
        self.assertTrue({"aster", "aster-acp", "aster-office-cli"} <= names)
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
