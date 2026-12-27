"""Run the K tool manager against a disposable store without fetching packages."""
import json
import os
from pathlib import Path
import subprocess
import unittest

from test_k_cli_exec import ToolHome, digest, write


class Queries(ToolHome):
    def test_cached_release_listing_identity_and_missing_cache(self):
        args = ("tool", "ls-remote", "uv", "--offline")
        self.assertIn(b"cached version metadata missing", self.cli(*args, status=1))
        cache = self.cache(["0.9.9", "1.0.0", "1.2.3-rc.2"], stable="1.0.0")
        self.assertEqual(self.cli(*args), b"0.9.9\n1.0.0\n1.2.3-rc.2\n")
        self.assertEqual(json.loads(self.cli(*args, "--json")), json.loads(cache.read_bytes())["listing"])
        write(cache, cache.read_text().replace("astral-sh/uv", "other/project"))
        self.cli(*args, "--json", status=1)

    def test_provider_labels_are_not_installation_paths(self):
        cache = self.cache(["20.1.0", "20.8.0"], "core:node", **{"lts": "20", "lts/*": "lts", "lts/iron": "20"})
        args = ("tool", "ls-remote", "node", "--offline")
        self.assertEqual(self.cli(*args), b"20.1.0\n20.8.0\n")
        self.assertEqual(json.loads(self.cli(*args, "--json"))["aliases"]["lts/*"], "lts")
        for bad in ["../a", "lts/%2e%2e/x", "a:b", "/else", "bad name"]:
            write(cache, json.dumps(json.loads(cache.read_bytes()) | {
                "listing": {"aliases": {bad: "20"}, "versions": []}}))
            self.cli(*args, status=1)
        self.cache(["1", "1"])
        self.cli("tool", "ls-remote", "uv", "--offline", status=1)

    def test_current_pointer_and_receipt_must_agree(self):
        self.assertEqual(json.loads(self.cli("tool", "ls", "--json")), [])
        self.install("1.2.3")
        record = (self.store / "receipts/uv/1.2.3.json").read_text()
        write(self.store / "receipts/uv.json", record)
        pointer = write(self.store / "current/uv", "1.2.3\n")
        self.assertEqual(json.loads(self.cli("tool", "ls", "--json")), [json.loads(record)])
        write(pointer, "2.0")
        self.assertIn(b"does not match", self.cli("tool", "ls", status=1))

    def test_argument_conflicts_and_missing_installations_do_not_change_files(self):
        before = self.declare("1").read_bytes()
        for args in [("install", "--locked", "uv"), ("uninstall", "--project", "uv"),
                     ("uninstall",), ("upgrade", "--pin")]:
            with self.subTest(args=args):
                self.cli("tool", *args, status=2)
        for args in [("install", "--offline", "uv@1"), ("use", "node@system", "not-registered@2"),
                     ("which", "unknown"), ("install", "--locked", "--offline")]:
            with self.subTest(args=args):
                self.cli("tool", *args, cwd=self.project, status=1)
        self.assertEqual(self.file.read_bytes(), before)
        self.assertFalse((self.store / "current/uv").exists())


@unittest.skipUnless(os.name == "posix", "disposable POSIX programs and dispatch shims")
class Tools(ToolHome):
    def tool(self, *args, status=0):
        return self.cli("tool", *args, cwd=self.project, status=status)

    def test_local_use_and_install_preserve_values_and_the_current_pointer(self):
        old = self.install("1.0.0")
        new = self.install("2.0.0")
        pointer = write(self.store / "current/uv", "2.0.0")
        write(self.store / "receipts/uv.json", (self.store / "receipts/uv/2.0.0.json").read_text())
        write(self.file, 'env { vars { var "KEPT" { value = "unchanged" } } }')
        actual = json.loads(self.tool("use", "uv@1", "uv@2", "uv@1", "node@system", "--json"))
        self.assertEqual([v["version"] for v in actual], ["1.0.0", "2.0.0", "system"])
        self.assertEqual(actual[-1]["origin"], "system")
        pinned = self.file.read_bytes()
        self.assertIn(b"unchanged", pinned)
        self.assertIn(b"1.0.0", pinned)
        self.assertIn(b"2.0.0", pinned)
        installed = json.loads(self.tool("install", "--offline", "uv", "--json"))
        self.assertEqual([r["version"] for r in installed], ["1.0.0", "2.0.0"])
        self.assertEqual(self.cli("exec", "--offline", "uv"), b"1.0.0\n")
        self.assertEqual(json.loads(self.tool("which", "uv", "--json")), {"name": "uv", "path": str(old)})
        self.assertEqual(self.file.read_bytes(), pinned)
        self.assertEqual(pointer.read_text(), "2.0.0")
        self.assertTrue(new.exists())
        self.assertFalse((self.store / "receipts/node.json").exists())

    def test_path_and_global_use_resolve_the_argument_root(self):
        external = self.project / "tools with spaces"
        node = write(external / "bin/node", "#!/bin/sh\nprintf node", True)
        output = json.loads(self.tool("use", "--global", "node@path:tools with spaces", "--json"))
        self.assertEqual(output[0]["origin"], "path")
        self.assertIn(str(external), (self.app / "env.acl").read_text())
        self.assertEqual(self.tool("which", "node").decode().strip(), str(node))
        self.assertEqual(self.cli("exec", "--offline", "node"), b"node")
        self.assertFalse(self.file.exists())
        self.assertFalse((self.store / "receipts/node.json").exists())

    def test_lock_capture_verification_and_companions(self):
        one = self.install("1.2.1")
        self.install("2.0.0")
        extra = write(one.parent / "resources/readme", "required")
        record = self.store / "receipts/uv/1.2.1.files.json"
        fields = json.loads(record.read_bytes())
        fields["files"]["resources/readme"] = digest(extra)
        write(record, json.dumps(fields))
        self.declare(["1", "2"])
        result = json.loads(self.tool("lock", "--offline", "--json"))
        self.assertEqual(Path(result["path"]), self.lock)
        self.assertEqual([t["version"] for t in result["tools"]], ["1.2.1", "2.0.0"])
        locked = self.lock.read_bytes()
        self.assertIn(b"aster.env-lock.v4", locked)
        self.assertIn(b"resources/readme", locked)
        self.install("1.9.0")
        self.assertEqual(self.cli("exec", "--locked", "--offline", "uv"), b"1.2.1\n")
        self.assertEqual(self.cli("exec", "--offline", "uv"), b"1.9.0\n")
        self.tool("install", "--locked", "--offline")
        extra.unlink()
        self.tool("install", "--locked", "--offline", status=1)
        self.assertEqual(self.lock.read_bytes(), locked)

    def test_project_shim_selects_the_callers_version_and_keeps_unowned_files(self):
        self.install("1")
        self.install("2")
        self.declare("1")
        outer = write(self.store / "shims/owned-elsewhere", "keep")
        stale = write(self.store / "shims/old", "#!/bin/sh\n# Aster project dispatch shim v1\nexit 9\n")
        self.assertIn(b"Rebuilt 1", self.tool("reshim"))
        self.assertFalse(stale.exists())
        self.assertEqual(outer.read_text(), "keep")
        shim = self.store / "shims/uv"
        self.assertTrue(os.access(shim, os.X_OK))
        self.declare("2", file=self.cwd / ".aster/env.acl")
        for directory, version in [(self.cwd, b"2\n"), (self.project, b"1\n")]:
            output = subprocess.run([shim, "--help"], cwd=directory, env=self.env, timeout=30,
                                    stdin=-3, capture_output=True)
            self.assertEqual((output.returncode, output.stdout), (0, version), output.stderr)

    def test_exact_uninstall_is_scoped_and_preview_is_read_only(self):
        old = self.install("1.2.3")
        other = self.install("2.0.0")
        outside = write(self.home / "kept", "unrelated")
        (old.parent / "link").symlink_to(outside)
        before = self.declare(["1.2.3", "2.0.0"]).read_bytes()
        self.tool("uninstall", "uv", status=1)
        args = ("uninstall", "uv@1.2.3", "--unpin", "--json")
        plan = json.loads(self.tool(*args, "--dry-run"))
        self.assertEqual(plan["wouldRemove"], ["1.2.3"])
        self.assertTrue(plan["dryRun"] and old.exists() and other.exists())
        self.assertEqual(self.file.read_bytes(), before)
        self.assertEqual(json.loads(self.tool(*args, "--yes"))["versions"], ["1.2.3"])
        self.assertFalse(old.parent.exists())
        self.assertTrue(other.exists())
        self.assertEqual(outside.read_text(), "unrelated")
        self.assertNotIn("1.2.3", self.file.read_text())
        self.assertEqual(self.cli("exec", "--offline", "uv"), b"2.0.0\n")

    def test_project_preview_only_matches_owned_selections(self):
        self.install("1.0.0")
        kept = self.install("2.0.0")
        self.declare("1")
        args = ("uninstall", "--project", "--json")
        plan = json.loads(self.tool(*args, "--dry-run"))
        self.assertEqual(plan["tools"], [{"name": "uv", "version": "1.0.0"}])
        self.assertTrue(kept.exists())
        self.tool(*args, "--yes")
        self.assertTrue(kept.exists())
        self.assertTrue(self.file.exists())

    def test_prune_tracks_projects_and_forgets_only_deleted_configs(self):
        one = self.install("1")
        two = self.install("2")
        self.declare("1")
        self.cli("exec", "--offline", "uv")
        args = ("prune", "--json")
        result = json.loads(self.tool(*args, "--dry-run"))
        self.assertTrue(result["dryRun"])
        self.assertEqual(result["tools"], [{"name": "uv", "version": "2"}])
        self.assertTrue(one.exists() and two.exists())
        self.tool(*args, "--yes", "--tools")
        self.assertTrue(one.exists())
        self.assertFalse(two.exists())
        self.file.unlink()
        self.assertEqual(json.loads(self.tool(*args, "--configs", "--yes"))["configs"], 1)
        self.assertEqual(json.loads((self.store / "env-sources-v1.json").read_bytes())["paths"], [])
        self.assertTrue(one.exists())

    def test_upgrade_preview_and_bump_preserve_other_projects(self):
        one = self.install("1.0.0")
        self.install("2.0.0")
        self.cache(["1.0.0", "2.0.0"])
        before = self.declare("1").read_bytes()
        other = self.declare("1.0.0", file=self.home / "other/.aster/env.acl")
        self.cli("exec", "--offline", "uv", cwd=other.parent.parent)
        args = ("upgrade", "--offline", "--bump", "--json")
        preview = json.loads(self.tool(*args, "--dry-run"))
        self.assertEqual(preview, [dict(name="uv", previous="1.0.0", version="2.0.0", request="2", changed=True)])
        self.assertEqual(self.file.read_bytes(), before)
        self.assertEqual(json.loads(self.tool(*args, "--prune")), preview)
        self.assertTrue(one.exists())
        self.assertEqual(self.cli("exec", "--offline", "uv"), b"2.0.0\n")
        self.assertEqual(self.cli("exec", "--offline", "uv", cwd=other.parent.parent), b"1.0.0\n")


if __name__ == "__main__":
    unittest.main()
