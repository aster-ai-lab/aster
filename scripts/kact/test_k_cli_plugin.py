"""Exercise the K plugin store, using private profiles and inert local fixtures."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import tomllib
import unittest

import replay
from toolchain import EXE


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires the K CLI")
class Plugins(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="K 插件 "))).resolve()
        self.home = self.root / "home"
        self.home.mkdir()
        self.env = replay.test_environment(self.home, 0)
        self.binary = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True) / ("aster" + EXE)
        self.app = self.home / ".aster"
        self.config = self.app / "config.toml"
        self.installed = self.app / "installed-plugins"
        self.registry = self.installed / "registry.json"
        self.trust = self.app / "trusted-plugins"
        self.src = self.plugin("source", "alpha")

    def plugin(self, folder, name, version="1.2.3"):
        src = self.root / folder
        (src / "skills/hello").mkdir(exist_ok=True, parents=True)
        (src / "skills/hello/SKILL.md").write_bytes(b"Content only.")
        self.write_manifest(src, name, version)
        return src

    @staticmethod
    def write_manifest(src, name, version):
        (src / "plugin.json").write_text(json.dumps(dict(name=name, version=version, description="只读")), encoding="utf-8")

    def cli(self, *args, status=0):
        result = subprocess.run([self.binary, "plugin", *args], cwd=self.root, env=self.env, stdin=-3,
                                capture_output=True, timeout=50)
        self.assertEqual(result.returncode, status, (args, result.stdout, result.stderr))
        return (result.stderr if status else result.stdout).decode()

    def rows(self):
        return {item["name"]: item for item in json.loads(self.cli("list", "--json"))}

    def install(self, src=None):
        self.cli("install", str(src or self.src), "--trust")

    def test_readonly_validation_and_trust_gate_leave_the_home_alone(self):
        self.assertEqual(self.rows(), {})
        self.assertEqual(json.loads(self.cli("marketplace", "list", "--json")), [])
        self.assertIn("No plugins", self.cli("list"))
        self.assertIn("alpha", self.cli("validate", self.src))
        self.assertIn("--trust", self.cli("install", self.src, status=1))
        self.assertIn("--json", self.cli("list", "--available", status=2))
        self.cli("details", "missing", status=1)
        self.cli("validate", self.root / "unknown", status=1)
        self.assertFalse(self.app.exists())

    def test_copy_refresh_and_uninstall_preserve_source(self):
        self.install()
        row = self.rows()["alpha"]
        path = Path(row["path"])
        self.assertEqual(path, self.installed / row["repo_key"])
        self.assertEqual(row["source"], str(self.src))
        self.assertEqual((row["status"], row["marketplace"], row["version"]), ("installed", None, "1.2.3"))
        self.assertIn("只读", self.cli("details", "alpha"))
        self.assertEqual(self.trust.read_text(encoding="utf-8").splitlines(), [str(path)])
        self.assertFalse(path.is_symlink())
        self.write_manifest(self.src, "alpha", "2")
        self.assertEqual(json.loads((path / "plugin.json").read_bytes())["version"], "1.2.3")
        self.cli("update", "alpha")
        self.assertEqual(self.rows()["alpha"]["version"], "2")
        self.assertEqual(json.loads((path / "plugin.json").read_bytes())["version"], "2")
        self.assertEqual(self.trust.read_text(encoding="utf-8").splitlines(), [str(path)])
        self.cli("rm", "alpha")
        self.assertEqual(self.rows(), {})
        self.assertFalse(path.exists())
        self.assertTrue((self.src / "plugin.json").is_file())
        self.assertEqual(self.trust.read_bytes(), b"")
        self.assertFalse(list(self.installed.glob(".stage-*")))

    def test_rejected_manifests_and_failed_refresh_preserve_previous_copy(self):
        self.install()
        before = self.registry.read_bytes(), self.trust.read_bytes()
        path = Path(self.rows()["alpha"]["path"])
        for content in ('{"name":', '{"name":"../bad"}', '{"name":"bad","version":3}', '{"name":"beta"}'):
            (self.src / "plugin.json").write_text(content)
            self.cli("update", "alpha", status=1)
            self.assertEqual((self.registry.read_bytes(), self.trust.read_bytes()), before)
            self.assertEqual(json.loads((path / "plugin.json").read_bytes())["name"], "alpha")
        self.write_manifest(self.src, "alpha", "2")
        self.trust.write_bytes(b"")
        self.cli("update", "alpha", status=1)
        self.assertEqual(self.rows()["alpha"]["version"], "1.2.3")
        self.assertEqual(self.trust.read_bytes(), b"")
        self.assertFalse(list(self.installed.glob(".stage-*")))

    def test_multiple_installations_and_bulk_refresh_preserve_each_other(self):
        other = self.plugin("second", "beta")
        with ThreadPoolExecutor(max_workers=2) as pool:
            list(pool.map(self.install, [other, self.src]))
        self.write_manifest(self.src, "alpha", "2")
        self.write_manifest(other, "beta", "3")
        self.cli("update")
        self.assertEqual({k: v["version"] for k, v in self.rows().items()}, {"alpha": "2", "beta": "3"})
        self.assertEqual(len(self.trust.read_text(encoding="utf-8").splitlines()), 2)
        self.cli("remove", "alpha")
        self.assertEqual(set(self.rows()), {"beta"})
        self.assertIn(self.rows()["beta"]["path"], self.trust.read_text(encoding="utf-8"))

    def test_multiple_plugins_require_confirmation_and_support_subdirectories(self):
        top = self.root / "suite"
        self.plugin("suite/first", "one")
        self.plugin("suite/second", "two")
        self.install(top)
        self.assertEqual(set(self.rows()), {"one", "two"})
        self.assertIn("--confirm", self.cli("uninstall", "one", status=1))
        self.assertEqual(len(self.rows()), 2)
        self.cli("uninstall", "--confirm", "one")
        self.assertEqual(self.rows(), {})
        self.install(str(top) + "#first")
        self.assertEqual(set(self.rows()), {"one"})
        self.cli("install", str(top) + "#../source", "--trust", status=1)
        self.assertEqual(set(self.rows()), {"one"})

    def test_data_cleanup_is_scoped_and_keep_data_is_respected(self):
        self.install()
        target = self.rows()["alpha"]["path"]
        key = hashlib.sha256(target.encode()).hexdigest()[:8]
        folder = self.app / "plugin-data/user" / key
        data = folder / "alpha/state"
        data.parent.mkdir(parents=True)
        data.write_bytes(b"user data")
        sibling = folder / "other"
        sibling.mkdir()
        self.cli("uninstall", "alpha", "--keep-data")
        self.assertEqual(data.read_bytes(), b"user data")
        self.install()
        self.cli("uninstall", "alpha")
        self.assertFalse(data.parent.exists())
        self.assertTrue(sibling.is_dir())

    def test_enable_disable_only_touch_user_plugin_preferences(self):
        self.app.mkdir()
        self.config.write_bytes(b'# keep\r\n[plugins]\r\nenabled = ["other"]\r\n\r\n[ui]\r\nmode = "custom"\r\n')
        self.install()
        for state in ("enable", "disable", "disable", "enable"):
            self.cli(state, "alpha")
            data = self.config.read_bytes()
            self.assertTrue(data.startswith(b"# keep\r\n"))
            self.assertIn(b'[ui]\r\nmode = "custom"\r\n', data)
            item = tomllib.loads(data.decode())["plugins"]
            self.assertIn("other", item["enabled"])
            self.assertEqual("alpha" in item["enabled"], state == "enable")
            self.assertEqual("alpha" in item.get("disabled", []), state == "disable")
        self.assertEqual(item["enabled"].count("alpha"), 1)

    def test_malformed_registry_and_forged_paths_cannot_remove_unrelated_content(self):
        self.installed.mkdir(parents=True)
        for bad in (b"not-json", b'{"version":2,"repos":{}}', b'{"version":1,"repos":[]}'):
            self.registry.write_bytes(bad)
            self.cli("list", "--json", status=1)
            self.cli("install", self.src, "--trust", status=1)
            self.assertEqual(self.registry.read_bytes(), bad)
        self.registry.unlink()
        self.install()
        doc = json.loads(self.registry.read_bytes())
        next(iter(doc["repos"].values()))["path"] = str(self.src)
        self.registry.write_text(json.dumps(doc))
        self.cli("uninstall", "alpha", status=1)
        self.assertTrue((self.src / "plugin.json").exists())

    @unittest.skipUnless(os.name == "posix", "requires POSIX symlinks")
    def test_linked_content_and_configuration_are_not_followed(self):
        target = self.root / "outside"
        target.write_bytes(b"# preserve\n")
        (self.src / "pointer").symlink_to(target)
        (self.src / "loop").symlink_to(self.src)
        self.install()
        folder = Path(self.rows()["alpha"]["path"])
        self.assertFalse((folder / "pointer").is_symlink())
        self.assertFalse((folder / "loop").exists())
        self.config.symlink_to(target)
        self.cli("enable", "alpha", status=1)
        self.assertEqual(target.read_bytes(), b"# preserve\n")
