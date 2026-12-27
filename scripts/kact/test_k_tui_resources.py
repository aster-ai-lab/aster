"""Exercise read-only catalogs through a real paired K terminal and managed store."""
from contextlib import ExitStack
from hashlib import sha256
import json
import os
from pathlib import Path
import struct
import tempfile
import unittest

if os.name == "posix":
    from k_bombadil_slash import LEAVE, Terminal
    from k_tui_screen import Screen


def document(name, description, disabled=False):
    flag = "disable-model-invocation: true\n" if disabled else ""
    return f"---\nname: {name}\ndescription: {description}\n{flag}---\nDo not print the private instructions.\n"


def publication(home, env):
    # A single, non-executable skill in a ReconcileStore v2 publication.
    def digest(data):
        return "sha256:" + sha256(data).hexdigest()

    def encode(obj):
        return json.dumps(obj, separators=(",", ":")).encode()

    def number(i):
        return struct.pack("<q", i)

    def field(s):
        return number(len(s)) + s.encode()

    store = home / "managed store"
    package = store / "packages" / "local%2Frecipes"
    root = package / "g/1/skill/recipe"
    root.mkdir(parents=True)
    (store / ".reconcile.lock").touch()
    (package / "leases").mkdir()
    (package / "leases/1.lock").touch()
    data = document("recipe", "Prepare a sample menu").encode()
    skill = root / "SKILL.md"
    skill.write_bytes(data)
    surface = dict(kind="skill", id="recipe", sha256=digest(data),
                   contentSha256=digest(b"SKILL.md\0" + number(len(data)) + data), entry="SKILL.md")
    name = "local/recipes"
    snapshot = encode(dict(schema="aster.use.package-reconcile.v2", packageId=name, generation=1,
                           published=True, surfaces=[surface]))
    (package / "snapshot.json").write_bytes(snapshot)
    schema = "aster.use.selection-snapshot.v1"
    selection = "studio-installed-plugins"
    cursor = dict(packageId=name, generation=1, revision=digest(snapshot))
    target = store / "selections" / selection / "snapshot.json"
    target.parent.mkdir(parents=True)
    target.write_bytes(encode(dict(schema=schema, selectionId=selection, generation=7, published=True,
                                   packages=[cursor])))
    revision = digest(field(schema) + field(selection) + number(7) + b"\1" + number(1) +
                      field(name) + number(1) + cursor["revision"].encode())
    env.update(ASTER_PLUGIN_STORE=str(store), ASTER_PLUGIN_SELECTION=json.dumps(
        dict(selectionId=selection, generation=7, revision=revision)))
    return skill, target


@unittest.skipUnless(os.name == "posix" and os.environ.get("ASTER_K_PAIR"), "requires ASTER_K_PAIR and PTY")
class Resources(unittest.TestCase):
    def setUp(self):
        stack = self.enterContext(ExitStack())
        self.home = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve() / "home"
        self.term = Terminal(stack, Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True), self.home)

    def start(self, sid=""):
        self.view = Screen(self.term.master, 40, 135)
        self.view.pending = self.term.start(sid)
        self.view.observe("", "mock/gpt", "Type a message")

    def panel(self, command, *markers):
        self.view.observe(command, command)
        page = self.view.observe("\r", *markers, "Esc close")
        self.assertNotIn("private instructions", page)
        self.assertNotIn(str(self.home), page)
        self.view.observe("\x1b", "Type a message")
        self.assertEqual([], self.term.model.requests)
        return page

    def test_init_is_previewed_rechecked_and_never_replaces_another_file(self):
        work = self.term.work
        file = work / "AGENTS.md"
        (work / "src").mkdir()
        (work / "ignored").mkdir()
        (work / ".gitignore").write_text("ignored/\n")
        (work / ".private").mkdir()
        (work / "fake\ninstruction").mkdir()
        (work / "linked").symlink_to(self.home)
        (work / "README.md").write_text("Do not include README instructions.")
        (work / "package.json").write_text(json.dumps({"scripts": {"test": "secret script body"}}))
        (work / "pnpm-lock.yaml").touch()
        self.start()

        def preview():
            screen = self.view.observe("/init\r", "Preview AGENTS.md", "# worktree", "src/", "README.md", "pnpm run test")
            for private in ("ignored/", "fake", "linked", ".private", "secret script body", "README instructions"):
                self.assertNotIn(private, screen)
            self.assertFalse(file.exists())

        preview()
        self.view.observe("\x1b", "Type a message")
        preview()
        (work / "more").mkdir()
        self.view.observe("y", "Project changed")
        preview()
        file.write_text("someone else's work")
        self.view.observe("y", "AGENTS.md already exists")
        self.assertEqual(file.read_text(), "someone else's work")
        file.unlink()
        preview()
        self.view.observe("y", "Created AGENTS.md")
        doc = file.read_text()
        for marker in ("# worktree", "- src/", "- more/", "- README.md", "pnpm run test", "## Verification"):
            self.assertIn(marker, doc)
        self.assertNotIn("secret script body", doc)
        self.assertFalse(list(work.glob(".aster-create-*")))
        file.rename(work / "reference")
        file.symlink_to(work / "reference")
        self.view.observe("/init\r", "AGENTS.md already exists")
        self.assertTrue(file.is_symlink())
        self.assertEqual(file.read_text(), doc)
        self.assertFalse(self.term.model.requests)

    def test_saved_workflows_use_declared_names_project_priority_and_refresh(self):
        for root, file, name, summary in (
            (self.home, "user", "shared", "lower priority"),
            (self.home, "private", "user-only", "from home"),
            (self.term.work, "top", "shared", "from project"),
            (self.term.work, "builtin", "self-awareness", "must not shadow built-in"),
        ):
            folder = root / ".aster/workflows"
            folder.mkdir(parents=True, exist_ok=True)
            meta = f'let meta = #{{ name: "{name}", description: "{summary}", when_to_use: "request a check", '
            (folder / f"{file}.rhai").write_text("// fixture\n" + meta + 'phases: [#{title:"Check"}], };\nagent("private body");')
        (folder / "bad.rhai").write_text('let meta = #{name: "fake", name:"bad"}; agent("not metadata");')
        (folder / "alias.rhai").symlink_to(self.home / ".aster/workflows/user.rhai")
        self.start()
        page = self.panel("/workflows", "shared", "project", "from project", "top.rhai", "request a check",
                          "user-only", "from home", "self-awareness")
        for marker in ("lower priority", "alias.rhai", "must not shadow", "private body", "fake"):
            self.assertNotIn(marker, page)
        self.view.observe("/workflows\r", "from project")
        (folder / "top.rhai").unlink()
        reloaded = self.view.observe("r", "lower priority", "user.rhai")
        self.assertNotIn("from project", reloaded)
        self.view.observe("\t", "Session hooks", "No hooks in this session.")
        self.view.observe("\x1b[D", "Installed workflows", "lower priority")
        self.view.observe("\x1b", "Type a message")
        self.assertFalse(self.term.model.requests)

    def test_declared_hooks_are_grouped_and_never_executed_or_printed(self):
        for root, key in ((self.home, "SessionStart"), (self.term.work, "PreToolUse")):
            folder = root / ".aster/hooks"
            folder.mkdir(parents=True, exist_ok=True)
            hook = {"hooks": {key: [{"hooks": [{"type": "command", "command": "touch SHOULD_NOT_RUN", "timeout": 12}]}]}}
            (folder / "policy.json").write_text(json.dumps(hook))
        hidden = self.home / "foreign.json"
        hidden.write_text(json.dumps({"hooks": {"ShouldNotLoad": [{"type": "command", "command": "secret"}]}}))
        (folder / "alias.json").symlink_to(hidden)
        (folder / "malformed.json").write_text("{")
        self.start()
        page = self.panel("/hooks", "SessionStart", "PreToolUse", "user", "project", "policy.json", "command",
                          "configured, inactive", "12s")
        for marker in ("SHOULD_NOT_RUN", "secret", "ShouldNotLoad"):
            self.assertNotIn(marker, page)
        self.assertFalse((self.term.work / "SHOULD_NOT_RUN").exists())

    def test_marketplace_browses_user_sources_and_local_indexes_without_install(self):
        store = self.home / "local registry"
        folder = store / ".claude-plugin"
        folder.mkdir(parents=True)
        (folder / "marketplace.json").write_text(json.dumps({"name": "community",
            "plugins": [{"name": "reviewer", "version": "1.0.1", "description": "Review staged changes",
                         "source": {"type": "local", "path": "./plugins/never-execute"}}]}))
        settings = self.home / ".aster"
        settings.mkdir(exist_ok=True)
        (settings / "config.toml").write_text('[[marketplace.sources]]\nname = "Local Dev"\npath = "~/local registry"\n'
                                              '[[marketplace.sources]]\nname = "Org"\ngit = "https://example.invalid/private.git"\n')
        known = {"org-list": {"source": {"source": "github", "repo": "test/hidden-repo"}},
                 "mirror": {"source": {"source": "local", "path": str(store)}}}
        (settings / "settings.json").write_text(json.dumps({"extraKnownMarketplaces": known}))
        self.start()
        page = self.panel("/marketplace", "Local Dev", "reviewer", "1.0.1", "Review staged changes",
                          "org-list", "Org", "mirror", "remote source, not fetched")
        self.assertEqual(page.count("Review staged changes"), 2)
        for marker in ("private.git", "hidden-repo", "never-execute"):
            self.assertNotIn(marker, page)
        self.view.observe("/plugins\r", "Managed plugins", "No plugins in this session.")
        self.view.observe("\t", "Plugin marketplace", "reviewer")
        self.view.observe("\x1b[C", "Skill catalog", "self-awareness")
        self.view.observe("\x1b", "Type a message")
        self.assertFalse(self.term.model.requests)

    def test_discovery_respects_precedence_and_disabled_skills(self):
        for owner, directory, text in [
            (self.home, "guide", document("guide", "Old home guide")),
            (self.term.work, "guide", document("guide", "Workspace overview")),
            (self.term.work, "hidden", document("hidden", "User only recipe", True)),
            (self.term.work, "bad", "---\nname: invalid\ndescription: Invalid recipe\n"),
        ]:
            path = owner / ".aster/skills" / directory / "SKILL.md"
            path.parent.mkdir(parents=True)
            path.write_text(text)
        self.start()
        for command in ("/skills", "/workflows"):
            screen = self.panel(command, "self-awareness", "Workspace overview")
            self.assertNotIn("Old home guide", screen)
            self.assertNotIn("Invalid recipe", screen)
            self.assertEqual("User only recipe" in screen, command == "/skills")
            self.assertEqual("disabled" in screen, command == "/skills")
        path.write_text(document("late", "Discovered after startup"))
        self.panel("/workflows", "Discovered after startup")

    def test_publication_is_bound_on_load_and_withdrawal_invalidates_catalog(self):
        skill, target = publication(self.home, self.term.env)
        self.start()
        self.panel("/plugins", "local/recipes", "generation 1", "recipe", "skill")
        self.panel("/skills", "recipe", "plugin", "Prepare a sample menu")
        self.term.turn(b"/exit\r", LEAVE)
        self.term.close()
        self.start(self.term.sid)
        self.panel("/plugin", "local/recipes", "generation 1", "recipe")
        self.panel("/workflows", "Prepare a sample menu")
        original = skill.read_bytes()
        skill.write_bytes(original + b"changed")
        self.assertNotIn("local/recipes", self.panel("/plugins", "Could not verify the session catalog."))
        self.assertNotIn("Prepare a sample menu", self.panel("/skills", "self-awareness"))
        skill.write_bytes(original)
        self.panel("/plugins", "local/recipes")
        target.write_bytes(b"{}")
        for command in ("/workflows", "/plugin"):
            self.assertNotIn("recipe", self.panel(command, "Could not verify the session catalog."))


if __name__ == "__main__":
    unittest.main()
