"""Local catalog lifecycle and provenance, in disposable K CLI profiles."""
import json
import os
from pathlib import Path
import tomllib
import unittest

import test_k_cli_plugin as fixtures


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires the K CLI")
class Marketplaces(unittest.TestCase):
    setUp = fixtures.Plugins.setUp
    cli = fixtures.Plugins.cli
    plugin = fixtures.Plugins.plugin
    write_manifest = staticmethod(fixtures.Plugins.write_manifest)
    rows = fixtures.Plugins.rows
    install = fixtures.Plugins.install

    def catalog(self, folder="Public Tools", label="Team Tools", plugin="runner", prefix=".grok-plugin"):
        path = self.root / folder
        self.plugin(f"{folder}/plugins/runner", plugin)
        index = path / prefix / "marketplace.json"
        index.parent.mkdir(parents=True)
        doc = dict(name=label, plugins=[
            dict(name=plugin, version="1.2.3", description="预览", source=dict(type="local", path="./plugins/runner"))
        ])
        index.write_text(json.dumps(doc), encoding="utf-8")
        return path, index, doc

    def sources(self):
        return json.loads(self.cli("marketplace", "list", "--json"))

    def listings(self):
        return json.loads(self.cli("list", "--available", "--json"))

    def add(self, path):
        self.cli("marketplace", "add", path)

    def test_add_browse_install_refresh_and_remove_owned_plugins(self):
        self.app.mkdir()
        self.config.write_bytes(b"# user\n[ui]\nmode = 'custom'\n")
        path, index, doc = self.catalog()
        self.add(path)
        self.assertEqual(self.sources(), [dict(name="Public Tools", kind="local", source=dict(path=str(path)))])
        self.assertFalse(self.installed.exists())
        self.assertEqual(self.rows(), {})
        self.assertEqual(self.listings(), [dict(status="available", name="runner", version="1.2.3",
                                                description="预览", marketplace="Public Tools", skill_count=1,
                                                has_hooks=False, has_agents=False, has_mcp=False)])
        self.assertFalse(self.trust.exists())
        self.install("runner")
        row = self.rows()["runner"]
        self.assertEqual(row["marketplace"], "Public Tools")
        self.assertEqual(self.listings(), [row])
        self.assertEqual(row["version"], "1.2.3")
        self.install()
        doc["plugins"][0]["version"] = "1.2.4"
        index.write_text(json.dumps(doc))
        self.write_manifest(path / "plugins/runner", "runner", "1.2.4")
        self.cli("marketplace", "update", "Public Tools")
        self.assertEqual(self.rows()["runner"]["version"], "1.2.3")
        self.cli("update", "runner")
        self.assertEqual(self.rows()["runner"]["version"], "1.2.4")
        self.cli("marketplace", "remove", str(path))
        self.assertEqual(set(self.rows()), {"alpha"})
        self.assertFalse(Path(row["path"]).exists())
        self.assertTrue(index.is_file())
        self.assertEqual(self.sources(), [])
        self.assertEqual(tomllib.loads(self.config.read_text()), {"ui": {"mode": "custom"}})
        self.assertIn(b"# user", self.config.read_bytes())

    def test_duplicates_ambiguity_and_qualified_selection(self):
        first, _, _ = self.catalog("one", "First")
        second, index, doc = self.catalog("two", "Second", prefix=".claude-plugin")
        doc["plugins"][0]["source"] = "./plugins/runner"
        index.write_text(json.dumps(doc))
        self.add(first)
        before = self.config.read_bytes()
        self.cli("marketplace", "add", first, status=1)
        self.assertEqual(before, self.config.read_bytes())
        self.add(second)
        self.assertEqual(len(self.listings()), 2)
        self.cli("install", "runner", "--trust", status=1)
        self.assertEqual(self.rows(), {})
        self.install("runner@two")
        self.assertEqual(self.rows()["runner"]["marketplace"], "two")
        self.cli("marketplace", "remove", "one")
        self.assertIn("runner", self.rows())
        self.cli("marketplace", "update")
        self.cli("marketplace", "update", "missing", status=1)

    def test_traversal_duplicate_entries_and_mismatched_plugin_are_rejected(self):
        path, index, doc = self.catalog()
        for src in ("../../source", "/outside", ".\\..\\source", "plugins/missing"):
            doc["plugins"][0]["source"] = src
            index.write_text(json.dumps(doc))
            self.cli("marketplace", "add", path, "--force", status=1)
            self.assertFalse(self.config.exists())
        doc["plugins"][0]["source"] = "plugins/runner"
        doc["plugins"].append(doc["plugins"][0])
        index.write_text(json.dumps(doc))
        self.cli("marketplace", "add", path, status=1)
        doc["plugins"].pop()
        doc["plugins"][0]["name"] = "other"
        index.write_text(json.dumps(doc))
        self.add(path)
        self.cli("install", "other", "--trust", status=1)
        self.assertEqual(self.rows(), {})
        self.assertFalse(self.trust.exists())
        index.write_bytes(b"{")
        self.cli("marketplace", "update", status=1)
        self.cli("list", "--json", "--available", status=1)

    def test_strict_and_managed_sources_stay_effective(self):
        path, _, _ = self.catalog()
        self.app.mkdir()
        requirements = self.app / "requirements.toml"
        requirements.write_text("strict_known_marketplaces = []\n")
        self.cli("marketplace", "add", path, "--force", status=1)
        self.cli("install", self.src, "--trust", status=1)
        self.assertFalse(self.config.exists())
        self.assertFalse(self.trust.exists())
        requirements.write_text('[[marketplace.sources]]\nname = "company"\npath = ' +
                                json.dumps(str(path), ensure_ascii=False) + "\n", encoding="utf-8")
        self.assertEqual(self.sources()[0]["name"], "company")
        self.cli("marketplace", "remove", "company", status=1)
        self.assertFalse(self.config.exists())
        self.assertEqual(self.sources()[0]["name"], "company")

    def test_manual_configuration_and_unrelated_sections_are_preserved(self):
        path, _, _ = self.catalog()
        self.app.mkdir()
        config = ('# preserve\r\n[[marketplace.sources]]\r\nname = "manual"\r\npath = ' +
                  json.dumps(str(path), ensure_ascii=False) + '\r\n[plugins]\r\nenabled = ["alpha"]\r\n')
        self.config.write_bytes(config.encode())
        self.cli("marketplace", "remove", "manual")
        after = self.config.read_bytes()
        self.assertIn(b'# preserve\r\n', after)
        self.assertEqual(tomllib.loads(after.decode()), {"plugins": {"enabled": ["alpha"]}})

    @unittest.skipUnless(os.name == "posix", "requires POSIX symlinks")
    def test_manifest_must_not_select_an_external_symlink(self):
        path, index, doc = self.catalog()
        (path / "link").symlink_to(self.src)
        doc["plugins"][0]["source"] = "./link"
        index.write_text(json.dumps(doc))
        self.cli("marketplace", "add", path, status=1)
        self.assertFalse(self.config.exists())

    def test_multiple_sources_do_not_break_memory_or_mcp_management(self):
        import subprocess
        first, _, _ = self.catalog("one", "First")
        second, _, _ = self.catalog("two", "Second", "beta")
        self.add(first)
        self.add(second)
        for args in (("mcp", "list", "--json"), ("memory", "clear", "--yes")):
            result = subprocess.run([self.binary, *args], cwd=self.root, env=self.env,
                                    stdin=-3, capture_output=True, timeout=45)
            self.assertEqual(result.returncode, 0, (args, result.stdout, result.stderr))
        self.assertEqual([source["name"] for source in self.sources()], ["one", "two"])

    def test_optional_index_enriches_browsing_without_granting_trust(self):
        path, index, _ = self.catalog("团队", "internal")
        root = path / "plugins/runner"
        for f in ("agents/a.md", "hooks/hooks.json", ".mcp.json"):
            file = root / f
            file.parent.mkdir(exist_ok=True)
            file.write_bytes(b"{}")
        components = dict(skills=[dict(name="hello", description="from catalog")])
        catalog = index.with_name("plugin-index.json")
        catalog.write_text(json.dumps(dict(version=1, plugins=dict(runner=dict(components=components)))))
        self.add(path)
        row, = self.listings()
        self.assertEqual(row["marketplace"], "团队")
        self.assertEqual(row["components"], components)
        self.assertTrue(row["has_mcp"] and row["has_hooks"] and row["has_agents"])
        self.assertFalse(self.trust.exists())
        catalog.write_bytes(b"not an index")
        self.assertNotIn("components", self.listings()[0])
