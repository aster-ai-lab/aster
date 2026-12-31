"""Check K model, effort, mode and workspace file selection in disposable homes."""
from contextlib import ExitStack
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import unittest

if os.name == "posix":
    import termios
    from k_bombadil_slash import ENTER, FRAME, LEAVE, Terminal
    from k_tui_screen import Screen
    from live_cli import verify_child


@unittest.skipUnless(os.name == "posix" and os.environ.get("ASTER_K_PAIR"), "requires ASTER_K_PAIR and PTY")
class Selection(unittest.TestCase):
    def setUp(self):
        stack = self.enterContext(ExitStack())
        self.home = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve() / "home"
        self.term = Terminal(stack, Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True), self.home)
        self.config = Path(self.term.env["ASTER_CONFIG"])
        self.term.add_model()

    def opened(self, first, *markers):
        self.view = Screen(self.term.master, 40, 135)
        self.view.pending = first
        self.assertTrue(verify_child(self.term.proc.pid, self.term.pair / "aster-acp"))
        return self.view.observe("", *markers)

    def launch(self, *args, marker="Type a message", caption="mock/gpt"):
        term = self.term
        term.proc = subprocess.Popen([term.pair / "aster", "--fullscreen", *args],
            cwd=term.work, env=term.env, start_new_session=True,
            stdin=term.slave, stdout=term.slave, stderr=term.slave)
        screen = self.opened(term.turn(b"", ENTER, FRAME), marker, caption)
        # Discovery can publish the ID before the final effort annotation.
        deadline = time.monotonic() + 15
        while "(detecting…)" in screen and time.monotonic() < deadline:
            screen = self.view.observe("", marker, caption)
        self.assertNotIn("(detecting…)", screen)
        return screen

    def change(self, text, *markers):
        self.view.observe("/" + text, "/" + text)
        return self.view.observe("\r", *markers)

    def saved(self, sid):
        path, = (self.home / ".aster/sessions").glob(f"*/{sid}/summary.json")
        return json.loads(path.read_bytes())

    def close(self, *prompts):
        term = self.term
        term.turn(b"/exit\r", LEAVE)
        self.assertEqual(term.proc.wait(timeout=10), 0)
        self.assertEqual(termios.tcgetattr(term.slave), term.attrs)
        term.close()
        self.assertEqual([c["messages"][-1]["content"] for c in term.model.requests if c.get("stream")], list(prompts))
        if not prompts:
            self.assertFalse(term.model.requests)

    def edit_acl(self, body, marker):
        editor = Path(self.term.env["EDITOR"])
        editor.write_text('#!/bin/sh\nset -eu\nprintf "%s" "$1" > "$HOME/scratch-name"\n' + body + "\n")
        self.change("config", "Providers and models", "Press e to edit providers")
        data = self.term.turn(b"e", LEAVE, ENTER, FRAME)
        self.assertNotIn(b"synthetic-private", data)
        self.opened(data, marker)
        self.assertFalse(Path((self.home / "scratch-name").read_text()).exists())

    def test_extra_directories_are_local_and_revocable(self):
        from tool_contracts import Playback, Spec

        extra = self.home / "other folder"
        extra.mkdir()
        target = extra / "probe.txt"
        target.write_text("terminal-granted", encoding="utf-8")
        model = self.term.model
        self.launch()
        self.change(f"add-dir {extra}", "Read/write granted")
        self.assertEqual(model.requests, [])
        model.RequestHandlerClass = Playback
        for label, expected in [("granted", "terminal-granted"), ("revoked", "workspace_boundary_escape")]:
            model.active = Spec(label, "read", {"file_path": str(target)})
            model.sent, model.outputs, model.debug = 0, [], False
            self.view.observe(label, label)
            self.view.observe("\r", "RECORDED", "Add a follow-up")
            self.assertIn(expected, model.outputs[-1])
            if label == "granted":
                self.change("clear-dirs", "Session directory grants removed")
        self.close()

    def test_editor_validates_acl_cleans_up_and_detects_simultaneous_save(self):
        original = self.config.read_bytes().replace(b'api_key = "test"', b'api_key = "synthetic-private"')
        self.config.write_bytes(original)
        self.term.env["EXAMPLE_TEST_KEY"] = "synthetic-private"
        self.opened(self.term.start(), "mock/gpt")
        sid = self.term.sid
        self.edit_acl('printf "\\nproviders \\"broken\\" {\\n" >> "$1"', "Invalid provider or model")
        self.assertEqual(self.config.read_bytes(), original)
        self.edit_acl('exit 3', "Editor failed")
        self.assertEqual(self.config.read_bytes(), original)
        self.edit_acl('printf "\\n# concurrent\\n" >> "$ASTER_CONFIG"\nprintf "\\n# editor\\n" >> "$1"',
                      "Configuration changed or locked")
        concurrent = original + b"\n# concurrent\n"
        self.assertEqual(self.config.read_bytes(), concurrent)
        extra = '\nproviders "test-new" { base_url="http://127.0.0.1:9/v1" api_key=env("EXAMPLE_TEST_KEY") models "small" {} }\n'
        self.edit_acl(f"""printf '%s' '{extra}' >> "$1" """, "Configuration saved")
        self.assertEqual(self.config.read_bytes(), concurrent + extra.encode())
        self.assertEqual(self.config.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.saved(sid)["num_messages"], 0)
        self.close()
        self.opened(self.term.start(), "mock/gpt")
        self.assertNotIn("synthetic-private", self.change("config", "test-new/small", "mock/gpt"))
        self.view.observe("\x1b", "Type a message")
        self.change("model test-new/small", "Default model: test-new/small")
        self.assertEqual(self.saved(self.term.sid)["current_model_id"], "test-new/small")
        self.close()

    def test_import_claude_preview_cancel_revision_and_reload(self):
        cfg = self.home / ".claude/settings.json"
        cfg.parent.mkdir()
        source = json.dumps({"model": "claude-synthetic", "env": {"ANTHROPIC_API_KEY": "synthetic-private",
                            "ANTHROPIC_MODEL": "claude-synthetic"}, "hooks": {"PostToolUse": "never-copy"}})
        cfg.write_text(source)
        original = self.config.read_bytes()
        self.opened(self.term.start(), "mock/gpt")
        for mode in ("cancel", "race", "apply"):
            screen = self.change("import-claude", "claude/claude-synthetic", "Press y to add")
            self.assertNotIn("synthetic-private", screen)
            self.assertNotIn("never-copy", screen)
            self.assertEqual(self.config.read_bytes(), original)
            if mode == "cancel":
                self.view.observe("\x1b", "Type a message")
            elif mode == "race":
                original += b"\n# another setting\n"
                self.config.write_bytes(original)
                self.view.observe("y", "Configuration changed")
                self.assertEqual(self.config.read_bytes(), original)
            else:
                self.view.observe("y", "Claude models imported")
        updated = self.config.read_bytes()
        self.assertTrue(updated.startswith(original))
        self.assertEqual(updated.count(b'models "claude-synthetic"'), 1)
        self.assertIn(b'api_key = env("ANTHROPIC_API_KEY")', updated)
        self.assertNotIn(b"synthetic-private", updated)
        self.assertNotIn(b"never-copy", updated)
        self.assertEqual(cfg.read_text(), source)
        self.change("import-claude", "Provider claude already exists")
        self.view.observe("\x1b", "Type a message")
        self.assertEqual(self.config.read_bytes(), updated)
        self.close()
        self.opened(self.term.start(), "mock/gpt")
        self.change("config", "claude/claude-synthetic", "mock/gpt")
        self.view.observe("\x1b", "Type a message")
        self.close()

    def test_restore_selection_without_overwriting_another_session(self):
        self.opened(self.term.start(), "mock/gpt")
        first = self.term.sid
        self.change("model mock/alt low", "Default model: mock/alt", "mock/alt (low)")
        self.change("effort high", "mock/alt (high)")
        self.assertIn('reasoning_effort = "high"', self.config.read_text("utf-8"))
        record = self.saved(first)
        self.assertEqual(record["current_model_id"], "mock/alt")
        self.assertEqual(record["reasoning_effort"], "high")
        self.assertEqual(record["num_messages"], 0)
        self.close()
        self.opened(self.term.start(model="mock/alt"), "mock/alt")
        other = self.term.sid
        self.change("m mock/gpt default", "Default model: mock/gpt")
        saved = self.config.read_bytes()
        self.assertIn(b'default_model = "mock/gpt"', saved)
        self.change("model mock/unavailable", "Couldn't switch model")
        self.assertEqual(self.config.read_bytes(), saved)
        self.close()
        self.opened(self.term.start(first, model="mock/alt"), "mock/alt (high)")
        self.view.observe("/resume " + other, other)
        self.opened(self.term.turn(b"\r", LEAVE, ENTER, b"mock/gpt", FRAME), "mock/gpt")
        self.change("session-info", other)
        self.view.observe("\x1b", "mock/gpt")
        self.assertEqual(self.config.read_bytes(), saved)
        self.assertEqual(self.saved(first), record)
        self.assertEqual(self.term.sessions(), {first, other})
        self.close()

    def test_continue_and_explicit_model_override(self):
        self.opened(self.term.start(), "mock/gpt")
        sid = self.term.sid
        original = self.config.read_bytes()
        prompt = "session to continue"
        self.view.observe(prompt, prompt)
        self.view.observe("\r", "你好，", "Add a follow-up")
        self.change("model mock/alt low", "Default model: mock/alt (low)")
        self.close(prompt)
        self.config.write_bytes(original)
        screen = self.launch("--continue", marker=prompt, caption="mock/alt (low)")
        self.assertIn("mock/alt (low)", screen)
        self.change("session-info", sid)
        self.view.observe("\x1b", "mock/alt (low)")
        self.close(prompt)
        screen = self.launch("--resume", sid, "--model", "mock/gpt", marker=prompt)
        self.assertIn("mock/gpt", screen)
        self.assertNotIn("(low)", screen)
        self.assertEqual(self.config.read_bytes(), original)
        self.assertEqual(self.term.sessions(), {sid})
        self.close(prompt)

    def test_explicit_startup_modes(self):
        for args, expected in [(("--plan",), "Plan"), (("--yolo",), "YOLO"),
                               (("--permission-mode", "auto"), "Auto"),
                               (("--permission-mode=bypassPermissions",), "YOLO"),
                               (("--plan", "--permission-mode", "default"), "")]:
            with self.subTest(args=args):
                screen = self.launch(*args)
                self.assertIn("mock/gpt", screen)
                label, = [line for line in screen.splitlines() if "mock/gpt" in line]
                self.close()
                self.assertEqual(label.partition("mock/gpt")[2].strip(), expected)

    def test_unsubmitted_draft_keeps_profile_effort_unset(self):
        self.opened(self.term.start(), "mock/gpt")
        sid = self.term.sid
        self.view.observe("Frame7界", "Frame7界")
        self.view.observe("\x03", "Type a message")
        self.close()
        saved = self.saved(sid)
        self.assertEqual((saved["num_messages"], saved["num_chat_messages"]), (0, 0))
        self.assertEqual(saved["current_model_id"], "mock/gpt")
        self.assertNotIn("reasoning_effort", saved)
        self.assertNotIn("reasoning_effort_uses_default", saved)
        self.assertNotIn("Frame7界", json.dumps(saved, ensure_ascii=False))

    def test_managed_modes_and_cycle(self):
        folder = self.home / ".aster"
        folder.mkdir(exist_ok=True)
        pins = folder / "requirements.toml"
        self.term.env["GROK_AUTO_PERMISSION_MODE"] = "true"
        pins.write_text("[auto_mode]\nenabled = false\n[ui]\ndisable_bypass_permissions_mode = true\n")
        config = self.config.read_bytes()
        self.opened(self.term.start(), "mock/gpt")
        for name in ("auto", "yolo"):
            result = self.change(name, "Permission mode disabled by policy")
            self.assertNotIn("Switched to mode:", result)
        self.change("plan", "Switched to mode: Plan")
        self.view.observe("\x1b[Z", "Switched to mode: Normal")
        pins.write_text("[auto_mode]\nenabled = true\n[ui]\nyolo = false\n")
        self.view.observe("\x1b[Z", "Switched to mode: Auto")
        self.view.observe("\x1b[Z", "Switched to mode: Normal")
        self.change("yolo", "Permission mode disabled by policy")
        pins.write_text("[invalid\n")
        self.change("auto", "Permission mode disabled by policy")
        self.assertEqual(self.config.read_bytes(), config)
        self.close()

    def test_file_picker_preview_and_explicit_hidden_files(self):
        work = self.term.work
        (work / "manual").mkdir()
        (work / "manual/item_note.md").write_text("本地预览文本\n", "utf-8")
        (work / "manual/.gitignore").write_text("*_build.md\n")
        (work / "manual/item_build.md").write_text("ignored output")
        (work / ".item_dot.md").write_text("dotfile content")
        (work / "item_link.md").symlink_to(work / "manual/item_note.md")
        (work / "manual/item_bad\nname").write_text("multiline filename")
        self.opened(self.term.start(), "mock/gpt")
        visible = self.view.observe("read @item", "manual/item_note.md", "本地预览文本")
        for other in ("item_build.md", ".item_dot.md", "item_link.md", "item_bad"):
            self.assertNotIn(other, visible)
        self.view.observe("\r", "read @manual/item_note.md")
        self.view.observe("\x03", "Type a message")
        hidden = self.view.observe("@!item", ".item_dot.md", "item_build.md", "manual/item_note.md")
        self.assertNotIn("item_link.md", hidden)
        self.assertNotIn("item_bad", hidden)
        self.view.observe("_dot", "dotfile content")
        self.view.observe("\t", "@.item_dot.md")
        self.view.observe("\x03", "Type a message")
        self.close()


if __name__ == "__main__":
    unittest.main()
