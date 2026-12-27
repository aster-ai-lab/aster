"""K plugin Git contracts with a hermetic argv recorder and synthetic archives.

PATH contains only the test double. No remote, repository, branch, worktree or
real tag is used, including for the --push and --force cases.
"""
import io
import json
import os
from pathlib import Path
import sys
import tarfile
import tempfile
import unittest

import test_k_cli_plugin as fixtures


GIT = r'''
from pathlib import Path
import json,sys
base = Path(__file__).parent
args = sys.argv[1:]
while args and args[0] in ("--no-pager", "-c"):
    args = args[2 if args[0] == "-c" else 1:]
with (base/"calls").open("a") as log:
    print(json.dumps(args), file=log)
if (base/("fail-" + args[0])).exists():
    print("private-test-marker", file=sys.stderr)
    raise SystemExit(1)
if args[0] == "rev-parse":
    print((base/"revision").read_text())
elif args[0] == "archive":
    sys.stdout.buffer.write((base/"archive").read_bytes())
elif args[0] == "status":
    if (base/"dirty").exists():
        print(" M plugin.json")
elif args[0] == "ls-remote":
    print("b"*40 + "\tHEAD")
elif args[0] not in ("init", "fetch", "push", "tag"):
    raise SystemExit(2)
'''


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR") and os.name == "posix",
                     "requires the K CLI and a POSIX executable fixture")
class PluginGit(unittest.TestCase):
    cli = fixtures.Plugins.cli
    plugin = fixtures.Plugins.plugin
    write_manifest = staticmethod(fixtures.Plugins.write_manifest)
    rows = fixtures.Plugins.rows
    install = fixtures.Plugins.install

    def setUp(self):
        fixtures.Plugins.setUp(self)
        self.tools = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        executable = self.tools / "git"
        executable.write_text("#!" + sys.executable + "\n" + GIT)
        executable.chmod(0o700)
        self.env["PATH"] = str(self.tools)
        self.commit = "b" * 40
        self.rev = self.tools / "revision"
        self.rev.write_text(self.commit)
        self.log = self.tools / "calls"
        self.archive({"plugin.json": dict(name="alpha", version="1")})

    def archive(self, files):
        with tarfile.open(self.tools / "archive", "w", format=tarfile.USTAR_FORMAT) as archive:
            for name, item in files.items():
                data = json.dumps(item).encode()
                info = tarfile.TarInfo(name)
                info.size = len(data)
                archive.addfile(info, io.BytesIO(data))

    def calls(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []

    def test_pinned_remote_install_refresh_and_mismatched_revision(self):
        self.env["GROK_MARKETPLACE_REQUIRE_SHA"] = "1"
        self.cli("install", "org/repo", "--trust", status=1)
        self.assertFalse(self.calls())
        self.install("org/repo@" + self.commit)
        self.assertEqual(self.rows()["alpha"]["source"], "https://github.com/org/repo.git")
        self.assertEqual(self.calls()[1][-2:], ["https://github.com/org/repo.git", self.commit])
        self.assertEqual([row[0] for row in self.calls()], ["init", "fetch", "rev-parse", "archive"])
        old = self.registry.read_bytes(), self.trust.read_bytes()
        self.rev.write_text("c" * 40)
        self.cli("update", "alpha", status=1)
        self.assertEqual(self.calls()[-1][0], "rev-parse")
        self.assertEqual((self.registry.read_bytes(), self.trust.read_bytes()), old)
        self.assertEqual(self.rows()["alpha"]["version"], "1")
        self.assertFalse(list(self.installed.glob(".objects-*")))

    def test_named_ref_subdirectory_and_updates_are_recorded(self):
        self.archive({"plugins/tool/plugin.json": dict(name="tool", version="1"),
                      "other/plugin.json": dict(name="unrelated")})
        self.install("git@example.org:org/repo.git@branch#plugins/tool")
        self.assertEqual(self.calls()[1][-2:], ["git@example.org:org/repo.git", "branch"])
        self.assertEqual(list(self.rows()), ["tool"])
        self.rev.write_text("d" * 40)
        self.archive({"plugins/tool/plugin.json": dict(name="tool", version="2")})
        self.cli("update")
        self.assertEqual(self.rows()["tool"]["version"], "2")
        repo, = json.loads(self.registry.read_bytes())["repos"].values()
        self.assertEqual(repo["kind"]["git_ref"], "branch")
        self.assertEqual(repo["kind"]["subdir"], "plugins/tool")
        self.assertEqual(repo["kind"]["commit"], "d" * 40)

    def test_trust_gate_invalid_sources_and_archive_failure(self):
        self.cli("install", "team/repo", status=1)
        self.cli("install", "-u/repo", "--trust", status=2)
        self.cli("install", "--trust", "--", "-u/repo", status=1)
        for source in ("owner/repo@-n", "file:///tmp/x", "team/repo#../../other",
                       "https://user:dummy@example.org/dir.git", "team/repo@"):
            self.cli("install", source, "--trust", status=1)
        self.assertFalse(self.calls())
        self.archive({"../outside": {}, "plugin.json": dict(name="alpha")})
        self.cli("install", "team/repo", "--trust", status=1)
        self.assertFalse((self.installed / "outside").exists())
        self.assertFalse(self.registry.exists())
        self.assertFalse(self.trust.exists())
        self.assertFalse(list(self.installed.glob(".stage-*")))
        (self.tools / "fail-fetch").touch()
        error = self.cli("install", "team/repo@v1", "--trust", status=1)
        self.assertNotIn("private-test-marker", error)

    def test_tag_preview_dirty_repository_push_and_failures(self):
        self.write_manifest(self.src, "alpha", "V1.2.3")
        self.assertIn("Would create tag: v1.2.3", self.cli("tag", self.src, "--dry-run", "--push"))
        self.assertEqual(self.calls(), [["status", "--porcelain"]])
        (self.tools / "dirty").touch()
        self.cli("tag", self.src, status=1)
        self.assertTrue(all(cmd[0] == "status" for cmd in self.calls()))
        self.cli("tag", self.src, "--force", "--push")
        self.assertEqual(self.calls()[-2:], [["tag", "--force", "--", "v1.2.3"],
                                             ["push", "--force", "--no-follow-tags", "origin", "refs/tags/v1.2.3"]])
        (self.tools / "fail-tag").touch()
        self.cli("tag", self.src, "--force", "--push", status=1)
        self.assertEqual(self.calls()[-1][0], "tag")
        self.write_manifest(self.src, "alpha", "1\nbad")
        self.cli("tag", self.src, status=1)
        self.assertEqual(self.calls()[-1][0], "tag")

    def test_strict_sources_and_repository_name_case_are_enforced(self):
        self.app.mkdir()
        requirements = self.app / "requirements.toml"
        requirements.write_text('[[strict_known_marketplaces]]\nsource = "github"\nrepo = "Team/Tools"\n')
        self.cli("marketplace", "add", "team/tools", "--force", status=1)
        self.cli("install", "team/tools", "--trust", status=1)
        self.cli("install", self.src, "--trust", status=1)
        self.assertFalse(self.calls())
        self.cli("marketplace", "add", "Team/Tools", "--force")
        self.assertFalse(self.calls())
        self.install("Team/Tools")
        self.assertIn("alpha", self.rows())
        requirements.write_text('strict_known_marketplaces = []\n')
        self.cli("update", "alpha", status=1)

    def test_marketplace_probe_cache_refresh_failed_update_and_removal(self):
        url = "https://github.com/team/cat.git"
        index = dict(name="Catalog", plugins=[dict(name="hello", source="./plugins/hello")])
        self.archive({".grok-plugin/marketplace.json": index,
                      "plugins/hello/plugin.json": dict(name="hello", version="1")})
        (self.tools / "fail-ls-remote").touch()
        self.cli("marketplace", "add", "team/cat", status=1)
        self.assertFalse(self.config.exists())
        (self.tools / "fail-ls-remote").unlink()
        self.cli("marketplace", "add", "team/cat")
        self.assertEqual(self.calls()[-1], ["ls-remote", "--exit-code", "--", url, "HEAD"])
        self.cli("marketplace", "update")
        count = len(self.calls())
        row, = json.loads(self.cli("list", "--available", "--json"))
        self.assertEqual((row["name"], row["marketplace"]), ("hello", "cat"))
        self.assertEqual(count, len(self.calls()))
        (self.tools / "fail-fetch").touch()
        self.cli("marketplace", "update", "cat", status=1)
        self.assertEqual(json.loads(self.cli("list", "--available", "--json")), [row])
        (self.tools / "fail-fetch").unlink()
        self.install("hello@cat")
        self.assertEqual(self.rows()["hello"]["source"], url)
        self.cli("marketplace", "remove", "team/cat")
        self.assertEqual(self.rows(), {})
        self.assertEqual(json.loads(self.cli("marketplace", "list", "--json")), [])
