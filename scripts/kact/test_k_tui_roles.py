"""Verify K agent and task persona selection using an isolated paired process."""
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler
import json
import os
from pathlib import Path
import shlex
import tempfile
import unittest

if os.name == "posix":
    from k_bombadil_slash import ENTER, LEAVE, FRAME, Terminal
    from k_tui_screen import Screen
    from replay import CHUNKS, MAX_BYTES


class Delegation(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        size = int(self.headers.get("Content-Length", "-1"))
        if self.path != "/v1/chat/completions" or not 0 < size <= MAX_BYTES:
            self.send_error(400)
            return
        request = json.loads(self.rfile.read(size))
        self.server.requests.append(request)
        if not request.get("stream"):
            body = json.dumps(dict(choices=[dict(message=dict(role="assistant", content="[]"),
                                                  finish_reason="stop")])).encode()
            content_type = "application/json"
        else:
            streams = sum(bool(r.get("stream")) for r in self.server.requests)
            finish = "stop"
            if streams == 1:
                args = dict(tasks=[dict(agent="auditor", description="Verify example", prompt="CHECK_CHILD")])
                delta = {"tool_calls": [dict(index=0, id="call_task_role", type="function",
                                               function=dict(name="task", arguments=json.dumps(args)))]}
                finish = "tool_calls"
                # A file changing after the parent starts cannot change the
                # definition which the agent advertised for this turn.
                self.server.persona.write_text('instructions = "REPLACEMENT_PERSONA"\n')
            else:
                delta = {"content": "CHILD_OK" if "CHECK_CHILD" in json.dumps(request["messages"][-1])
                         and request["messages"][-1]["role"] == "user" else "PARENT_DONE"}
            packets = [dict(choices=[dict(index=0, delta=delta)]),
                       dict(choices=[dict(index=0, delta={}, finish_reason=finish)])]
            body = ("".join("data: " + json.dumps(p) + "\n\n" for p in packets) + "data: [DONE]\n\n").encode()
            content_type = "text/event-stream"
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


@unittest.skipUnless(os.name == "posix" and os.environ.get("ASTER_K_PAIR"), "requires ASTER_K_PAIR and PTY")
class Roles(unittest.TestCase):
    def setUp(self):
        stack = self.enterContext(ExitStack())
        self.home = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve() / "home"
        self.term = Terminal(stack, Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True), self.home)

    def opened(self, data, *markers):
        self.view = Screen(self.term.master, 40, 135)
        self.view.pending = data
        return self.view.observe("", "mock/gpt", *markers)

    def command(self, text, *markers):
        self.view.observe(text, text)
        return self.view.observe("\r", *markers)

    def editor(self, command, data, expected="Definition saved."):
        editor = Path(self.term.env["EDITOR"])
        editor.write_text('#!/bin/sh\nprintf "%s" ' + shlex.quote(data) + ' > "$1"\n')
        self.view.observe(command, command)
        self.opened(self.term.turn(b"\r", LEAVE, ENTER, FRAME), expected)

    def confirm_switch(self, name):
        self.command("/agents use " + name, "Switch this session", "y confirm")
        self.opened(self.term.turn(b"y", LEAVE, ENTER, FRAME), "Active agent changed.")

    def test_agent_edit_switch_default_cancel_and_delete(self):
        self.opened(self.term.start(), "Type a message")
        self.view.observe("/agents\r", "Agent definitions", "Active  general")
        self.view.observe("\t", "Task personas")
        self.view.observe("\x1b", "Type a message")
        doc = "---\nname: guide\ndescription: Friendly guide\n---\nSYNTHETIC_GUIDE\n"
        self.editor("/config-agents create guide", doc)
        path = self.home / ".aster/agents/guide.md"
        self.assertEqual(path.read_text(), doc)
        self.editor("/agents edit guide", doc.replace("guide\n---", "guide\ntools: Shell\n---"),
                    "Invalid definition")
        self.assertEqual(path.read_text(), doc)
        updated = doc.replace("Friendly", "Helpful")
        self.editor("/agents edit guide", updated)
        self.assertEqual(path.read_text(), updated)
        self.command("/agents", "Helpful guide")
        self.view.observe("\x1b", "Type a message")
        self.command("/agents default guide", "Set the default", "y confirm")
        self.view.observe("y", "Default agent saved.")
        self.confirm_switch("guide")
        self.assertEqual(self.term.sessions(), {self.term.sid})
        self.command("/agents", "Active  guide", "Default  guide")
        self.view.observe("\x1b", "Type a message")
        self.assertFalse(self.term.model.requests)
        self.view.observe("review sample\r", CHUNKS[0], "Add a follow-up")
        streams = [r for r in self.term.model.requests if r.get("stream")]
        self.assertEqual(len(streams), 1)
        self.assertIn("SYNTHETIC_GUIDE", streams[0]["messages"][0]["content"])
        self.term.turn(b"/exit\r", LEAVE)
        self.term.proc.wait(timeout=5)
        self.term.close()
        self.opened(self.term.start(), "Type a message")
        self.command("/agents", "Active  guide")
        self.view.observe("\x1b", "Type a message")
        self.confirm_switch("general")
        self.command("/agents default general", "Set the default", "y confirm")
        self.view.observe("y", "Default agent saved.")
        self.command("/agents delete guide", "Delete user agent guide")
        self.view.observe("n", "Type a message")
        self.assertTrue(path.is_file())
        self.command("/agents delete guide", "Delete user agent guide")
        path.write_text(doc)
        self.view.observe("y", "Definition changed")
        self.assertEqual(path.read_text(), doc)
        self.command("/agents delete guide", "Delete user agent guide")
        self.view.observe("y", "Definition deleted")
        self.assertFalse(path.exists())

    def test_persona_is_frozen_for_real_child_and_never_applied_to_parent(self):
        self.term.model.RequestHandlerClass = Delegation
        self.opened(self.term.start(options=("--permission-mode", "default")), "Type a message")
        source = 'description = "Audit example"\ninstructions = "FROZEN_PERSONA"\n'
        self.editor("/personas create auditor", source)
        self.editor("/personas edit auditor", source.replace("example", "fixture"))
        path = self.home / ".aster/personas/auditor.toml"
        self.term.model.persona = path
        self.command("/personas", "auditor", "Audit fixture")
        self.view.observe("\x1b", "Type a message")
        self.assertFalse(self.term.model.requests)
        self.view.observe("ROOT_TASK\r", "Permission requested: task", "CHECK_CHILD")
        self.assertEqual(sum(bool(r.get("stream")) for r in self.term.model.requests), 1)
        self.view.observe("1", "PARENT_DONE", "Add a follow-up")
        streams = [r for r in self.term.model.requests if r.get("stream")]
        self.assertEqual(len(streams), 3)
        task, = [item["function"] for item in streams[0]["tools"] if item["function"]["name"] == "task"]
        agents = task["parameters"]["properties"]["tasks"]["items"]["properties"]["agent"]["enum"]
        self.assertIn("auditor", agents)
        systems = [r["messages"][0]["content"] for r in streams]
        self.assertEqual(["FROZEN_PERSONA" in s for s in systems], [False, True, False])
        self.assertNotIn("REPLACEMENT_PERSONA", json.dumps(streams))
        self.assertIn("CHECK_CHILD", json.dumps(streams[1]))
        self.assertIn("CHILD_OK", json.dumps(streams[2]))
        self.command("/personas delete auditor", "Delete user persona auditor")
        self.view.observe("y", "Definition deleted")
        self.assertFalse(path.exists())

    def test_project_role_requires_explicit_review_and_cannot_become_user_default(self):
        folder = self.term.work / ".aster/agents"
        folder.mkdir(parents=True)
        file = folder / "local.md"
        file.write_text("---\nname: local\ndescription: Local agent\n---\nWORKSPACE_ROLE")
        (folder / "alias.md").symlink_to(file)
        self.opened(self.term.start(), "Type a message")
        page = self.command("/agents", "project:local", "Active  general")
        self.assertNotIn("project:alias", page)
        self.view.observe("\x1b", "Type a message")
        self.command("/agents default project:local", "Invalid or unavailable definition")
        self.command("/agents use project:local", "WORKSPACE_ROLE", "y confirm")
        self.view.observe("\x1b", "Type a message")
        self.assertFalse(self.term.model.requests)
        self.command("/agents use project:local", "WORKSPACE_ROLE", "y confirm")
        original = file.read_text()
        file.write_text(original.replace("WORKSPACE_ROLE", "CHANGED"))
        self.view.observe("y", "Definition changed. Nothing saved.")
        self.assertFalse(self.term.model.requests)
        file.write_text(original)
        self.confirm_switch("project:local")
        self.view.observe("project check\r", CHUNKS[0], "Add a follow-up")
        stream, = [r for r in self.term.model.requests if r.get("stream")]
        self.assertIn("WORKSPACE_ROLE", stream["messages"][0]["content"])
        self.assertFalse((self.home / ".aster/default-agent").exists())


if __name__ == "__main__":
    unittest.main()
