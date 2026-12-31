"""Exercise slash dispatch against the real paired ACP in an isolated workspace."""
import argparse
import fcntl
from http.server import ThreadingHTTPServer
import json
import os
from pathlib import Path
import select
import struct
import subprocess
import tempfile
import termios
import threading
import time

from chat_checks import CHUNKS, Model, QUESTION, interact, screen_reader, synchronized_frames, test_environment
from k_tui_screen import Screen


def check(client, workspace, env, server, ktui=False):
    root = Path(__file__).resolve().parents[3]
    inventory = root / "docs/evidence/code/2026-12-26-pure-k-aster-tui/registry.json"
    entries = json.loads(inventory.read_bytes())["slash"]
    names = {name for item in entries for name in [item["name"], *item["aliases"]]}
    observed = {}
    editor = workspace / "test editor"
    editor.write_text('#!/bin/sh\nprintf "saved draft\\n" > "$1"\n', encoding="utf-8")
    editor.chmod(0o700)
    env = dict(env, EDITOR=str(editor))
    observer = screen_reader(workspace, ktui)
    master, slave = os.openpty()
    proc = None
    pending = bytearray()
    consumed = bytearray()

    def wait_for(marker, *, rendered=False, response_to=None, caption=None, absent=()):
        end = time.monotonic() + 15
        inspected = 0
        while True:
            if rendered and pending:
                # A single PTY read can include both the model banner and its
                # dismissal. Require the banner and footer in the same frame.
                frames = (synchronized_frames(observer, consumed, pending, inspected) if caption is not None
                          else [(len(pending), observer(consumed + pending))])
                for inspected, screen in frames:
                    ready = caption is None or any(caption in line and b"Default model:" not in line
                                                   for line in screen.splitlines())
                    if ready and marker in screen and not any(m in screen for m in absent) and (response_to is None or (
                            b"Add a follow-up" in screen and 0 <= screen.rfind(response_to) < screen.rfind(marker))):
                        break
                else:
                    screen = None
                if screen is not None:
                    stop = inspected
                    break
            elif not rendered and marker in pending:
                stop = pending.index(marker) + len(marker)
                break
            if proc.poll() is not None or time.monotonic() >= end:
                raise AssertionError(f"Missing {marker!r}, tail {pending[-160:]!r}")
            if select.select([master], [], [], 0.1)[0]:
                pending.extend(os.read(master, 65536))
        consumed.extend(pending[:stop])
        del pending[:stop]
        if rendered:
            return screen

    def sessions():
        return {json.loads(path.read_bytes())["info"]["id"]
                for path in (workspace / ".aster/sessions").glob("*/*/summary.json")}

    def fresh(name):
        before = sessions()
        os.write(master, b"/" + name.encode() + b"\r")
        wait_for(b"\x1b[?1049l")
        wait_for(b"\x1b[?1049h")
        wait_for(b"mock/gpt")
        after = sessions()
        if not before < after or len(after - before) != 1:
            raise AssertionError(f"/{name} did not preserve history and create one session")
        observed[name] = "new"

    def quit_session(name):
        os.write(master, b"/" + name.encode() + b"\r")
        wait_for(b"\x1b[?1049l")
        if proc.wait(timeout=10) != 0:
            raise AssertionError(f"/{name} failed to exit cleanly")
        observed[name] = "quit"

    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 28, 100, 0, 0))
        proc = subprocess.Popen([client], cwd=workspace, env=env, stdin=slave, stdout=slave, stderr=slave)
        wait_for(b"mock/gpt")
        os.write(master, b"\x1b[200~draft\x1b[201~")
        wait_for(b"draft")
        os.write(master, b"\x03")
        wait_for(b"Type a message", rendered=True)
        sid, = sessions()
        os.write(master, b"/session-info\r")
        info = wait_for(b"Esc close", rendered=True)
        if b"Session ID: " + sid.encode() not in info or b"Model: mock/gpt" not in info:
            raise AssertionError("Displayed session does not match the active local session")
        os.write(master, b"\x1b")
        wait_for(b"Type a message", rendered=True)
        observed["session-info"] = "session-info"
        os.write(master, b"/help\r")
        wait_for(b"Tab shortcuts", rendered=True)
        os.write(master, b"\t")
        wait_for(b"Keyboard shortcuts", rendered=True)
        os.write(master, b"\x1b")
        wait_for(b"Type a message", rendered=True)
        observed["help"] = "help"
        for name in ("fullscreen", "full"):
            os.write(master, b"/minimal\r")
            wait_for(b"\x1b[?1049l")
            wait_for(b"\x1b[6n")
            inline_start = len(consumed)
            os.write(master, b"\x1b[1;1R")
            wait_for(b"ctrl+o transcript")
            observed["minimal"] = "minimal"
            if name == "fullscreen":
                os.write(master, b"/expand\r")
                wait_for(b"output")
                # The second 'l' in collapsed can reuse a cell from "minimal".
                if "No collapsed output" not in Screen(None, 28, 100).paint(consumed[inline_start:]):
                    raise AssertionError("Expected the empty /expand notice")
                observed["expand"] = "expand"
            os.write(master, b"/" + name.encode() + b"\r")
            wait_for(b"\x1b[?1049h")
            wait_for(b"mock/gpt")
            observed[name] = "fullscreen"
        for name in ("doctor", "terminal-check", "terminal-info", "terminal-setup"):
            os.write(master, b"/" + name.encode() + b"\r")
            page = wait_for(b"Aster Code Doctor", rendered=True)
            if not all(label in page for label in (b"Mode: fullscreen", b"Viewport:", b"Terminal:",
                                                     b"Clipboard:", b"Findings", b"Esc close")):
                raise AssertionError("Incomplete diagnostic panel for /" + name)
            os.write(master, b"\x1b")
            wait_for(b"Type a message", rendered=True)
            observed[name] = "doctor"
        os.write(master, b"/queue\r")
        page = wait_for(b"No queued prompts.", rendered=True)
        if b"Queued prompts" not in page or b"Esc close" not in page:
            raise AssertionError("Incomplete queue panel")
        os.write(master, b"\x1b")
        wait_for(b"Type a message", rendered=True)
        observed["queue"] = "queue"
        preview = workspace / "preview-混排.txt"
        preview.write_text("first\tline 🙂\n" + "α" * 2048 + "\nAFTER-BOUND\n", encoding="utf-8", newline="\n")
        os.write(master, b"@preview-")
        frame = wait_for(("❯ " + preview.name).encode(), rendered=True)
        if "1 first  line 🙂".encode() not in frame or "2 αα".encode() not in frame or b"AFTER-BOUND" in frame:
            raise AssertionError("Incomplete or unbounded file preview")
        os.write(master, b"\t")
        wait_for(("@" + preview.name).encode(), rendered=True)
        os.write(master, b"\x03")
        wait_for(b"Type a message", rendered=True)
        os.write(master, b"/edit-prompt\r")
        wait_for(b"saved draft", rendered=True)
        os.write(master, b"\x03")
        wait_for(b"Type a message", rendered=True)
        if sessions() != {sid}:
            raise AssertionError("Editor lost the active session")
        observed["edit-prompt"] = "edit-prompt"
        for name in ("rename", "title"):
            title = "retained-" + name
            command = f"/{name} {title}".encode()
            os.write(master, command)
            wait_for(command, rendered=True)
            os.write(master, b"\r")
            wait_for(b"Session renamed", rendered=True)
            os.write(master, b"/dashboard\r")
            page = wait_for(title.encode(), rendered=True)
            if sid.encode() not in page or b"[current]" not in page:
                raise AssertionError("Session title changed on the wrong record")
            os.write(master, b"\x1b")
            wait_for(b"Type a message", rendered=True)
            observed[name] = "rename"
        os.write(master, b"/cd .\r")
        wait_for(b"Directory set for /new", rendered=True)
        os.write(master, b"/cd\r")
        wait_for(b"Directory for new sessions", rendered=True)
        os.write(master, b"\x1b")
        wait_for(b"Type a message", rendered=True)
        observed["cd"] = "cd"
        for action, aliases, title, marker in [
            ("dashboard", ("dashboard", "agents-dashboard", "sessions"), b"Agent Dashboard", b"[current]"),
            ("resume", ("resume",), b"Resume session", b"Enter resume"),
            ("transcript", ("transcript", "log"), b"Conversation transcript", b"No messages in this session."),
            ("settings", ("settings", "preferences", "prefs"), b"Session settings", b"Mouse reporting"),
            ("theme", ("theme", "t"), b"Color theme", b"High contrast"),
            ("announcements", ("announcements",), b"Announcements", b"Welcome notices hidden"),
            ("gboom", ("gboom",), b"GBOOM!", b"GBOOM!"),
            ("jump", ("jump",), b"Jump to turn", b"Enter jump"),
            ("tutorial", ("tutorial", "tour", "onboarding"), b"Quick start", b"Review changes"),
            ("docs", ("docs", "howto", "guides"), b"How-to guides", b"/docs sessions"),
            ("release-notes", ("release-notes", "changelog"), b"Release notes", b"Interactive K terminal"),
            ("view-plan", ("view-plan", "show-plan", "plan-view"), b"Current plan", b"No plan for this session."),
            ("config-agents", ("config-agents", "agents"), b"Agent definitions", b"/agents create"),
            ("personas", ("personas",), b"Task personas", b"No custom personas."),
            ("voice", ("voice",), b"Voice dictation", b"Sign in to use dictation."),
            ("login", ("login",), b"Aster sign-in", b"Use a device code"),
            ("logout", ("logout",), b"Sign out of Aster", b"y sign out"),
            ("privacy", ("privacy",), b"Settings   Privacy", b"Sign in to manage this setting"),
            ("feedback", ("feedback",), b"Feedback", b"Ctrl+Tab Drafts"),
            ("config", ("config",), b"Providers and models", b"Press e to edit providers"),
            ("import-claude", ("import-claude",), b"Import Claude settings", b"No readable Claude settings"),
            ("skills", ("skills",), b"Skill catalog", b"self-awareness"),
            ("workflows", ("workflows",), b"Installed workflows", b"self-awareness"),
            ("plugins", ("plugins", "plugin"), b"Managed plugins", b"No plugins in this session."),
            ("marketplace", ("marketplace",), b"Plugin marketplace", b"No marketplace sources configured."),
            ("hooks", ("hooks",), b"Session hooks", b"No hooks in this session."),
            ("context", ("context",), b"Context usage", b"No measured prompt usage yet."),
        ]:
            for name in aliases:
                os.write(master, b"/" + name.encode() + b"\r")
                page = wait_for(marker, rendered=True)
                if title not in page or b"Esc close" not in page:
                    raise AssertionError("Incomplete panel for /" + name)
                os.write(master, b"\x1b")
                wait_for(b"Type a message", rendered=True)
                observed[name] = action
        os.write(master, b"/share\r")
        wait_for(b"Session sharing is temporarily disabled", rendered=True,
                 absent=(b"Share conversation", b"y upload and share"))
        observed["share"] = "unsupported"
        os.write(master, b"/init\r")
        page = wait_for(b"y create AGENTS.md", rendered=True)
        assert b"Preview AGENTS.md" in page and b"## Verification" in page
        os.write(master, b"\x1b")
        wait_for(b"Type a message", rendered=True)
        assert not (workspace / "AGENTS.md").exists()
        observed["init"] = "init"
        for name, action, label, state in [
            ("vim-mode", "vim-mode", "Vim mode", "on"),
            ("multiline", "multiline", "Multiline", "on"), ("ml", "multiline", "Multiline", "on"),
            ("compact-mode", "compact-mode", "Compact mode", "on"),
            ("timestamps", "timestamps", "Timestamps", "off"), ("timeline", "timeline", "Timeline", "on"),
            ("toggle-mouse-reporting", "toggle-mouse-reporting", "Mouse reporting", "off"),
            ("debug", "debug", "Debug overlay", "on"), ("scroll-debug", "scroll-debug", "Debug overlay", "on"),
        ]:
            for expected in (state, "on" if state == "off" else "off"):
                command = b"/" + name.encode()
                os.write(master, command)
                wait_for(command, rendered=True)
                os.write(master, b"\r")
                screen = wait_for(f"{label} {expected}".encode(), rendered=True)
                if label == "Debug overlay" and (b"Scroll 0  blocks 0" in screen) != (expected == "on"):
                    raise AssertionError("Unexpected debug state for /" + name)
            observed[name] = action
        for command, expected in [
            ("auto", "Auto"), ("auto", "Normal"), ("plan", "Plan"),
            ("yolo", "YOLO"), ("yolo", "Normal"),
        ]:
            os.write(master, f"/{command}\r".encode())
            page = wait_for(f"Switched to mode: {expected}".encode(), rendered=True)
            if expected != "Normal" and not any(
                    b"mock/gpt" in line and expected.encode() in line for line in page.splitlines()):
                raise AssertionError("Mode banner and model footer disagree")
            observed[command] = command
        config = Path(env["ASTER_CONFIG"])
        for name, args, expected, model, effort in [
            ("model", "mock/alt low", "mock/alt (low)", "mock/alt", "low"),
            ("effort", "high", "mock/alt (high)", "mock/alt", "high"),
            ("m", "mock/gpt default", "mock/gpt", "mock/gpt", "default"),
        ]:
            command = f"/{name} {args}".encode()
            os.write(master, b"\x1b[200~" + command + b"\x1b[201~")
            wait_for(command, rendered=True)
            os.write(master, b"\r")
            wait_for(f"✓ Default model: {model}".encode(), rendered=True, caption=expected.encode())
            saved = config.read_text(encoding="utf-8")
            if f'default_model = "{model}"' not in saved or f'reasoning_effort = "{effort}"' not in saved:
                raise AssertionError("Selected model and effort did not survive in ACL")
            observed[name] = "model" if name == "m" else name
        before = config.read_bytes()
        os.write(master, b"/model mock/unavailable\r")
        wait_for(b"Couldn't switch model", rendered=True)
        if config.read_bytes() != before or sessions() != {sid}:
            raise AssertionError("Rejected model changed persistent state")
        # Read distinct fresh output after each draft. The aliases must also
        # produce an ACP response, without sending a prompt to a model.
        for name, action, marker in [
            ("usage", "usage", b"0 prompt, 0 completion, 0 total"),
            ("memory", "memory", b"Stored memories: 0"),
            ("cost", "usage", b"0 prompt, 0 completion, 0 total"),
            ("imagine", "imagine", b"Connect one compatible image_gen"),
            ("imagine-video", "imagine-video", b"Connect one compatible image_to_video"),
            ("workflow", "workflow", b"Manage a run with pause"),
            ("loop", "loop", b"No scheduled loops."),
            ("tasks", "tasks", b"No background tasks."),
            ("mem", "memory", b"Stored memories: 0"),
            ("history", "history", b"Messages:"),
            ("flush", "flush", b"No pending memory writes."),
            ("dream", "dream", b"No pending memory observations to consolidate."),
            ("remember", "remember", b"Saved workspace memory."),
            ("mcps", "mcps", b"No MCP servers connected."),
        ]:
            command = b"/" + name.encode()
            if name == "loop":
                command += b" list"
            if name in ("imagine", "imagine-video"):
                command += b" no configured fixture"
            if name == "remember":
                command += b" Always check the changelog before release"
            os.write(master, command)
            wait_for(command, rendered=True)
            os.write(master, b"\r")
            response_to = command if name in ("loop", "imagine", "imagine-video") else b"/" + name.encode()
            reply = wait_for(marker, rendered=True, response_to=response_to)
            if name == "workflow" and b"No workflow runs in this session." not in reply:
                raise AssertionError("Unexpected workflow state")
            if name == "history" and (b"Tokens:" not in reply or b"Session:" not in reply):
                raise AssertionError("Incomplete ACP session statistics")
            observed[name] = action
        for name in ("copy", "export"):
            output = workspace / (name + " result.md")
            command = f"/{name} {output.name}".encode()
            os.write(master, command)
            wait_for(command, rendered=True)
            os.write(master, b"\r")
            notice = b"Saved to file" if name == "copy" else f"Conversation exported to {output.name}".encode()
            wait_for(notice, rendered=True)
            text = output.read_text("utf-8").strip()
            if name == "copy" and not text.startswith("No MCP servers connected."):
                raise AssertionError("Unexpected last response")
            if name == "export" and ("## User\n\n/usage" not in text or "## Assistant\n\nNo MCP servers connected." not in text):
                raise AssertionError("Incomplete Markdown export")
            observed[name] = name
        for name in ("home", "welcome"):
            os.write(master, b"/" + name.encode() + b"\r")
            wait_for(b"Type a message", rendered=True)
            os.write(master, b"\x1b")
            wait_for(b"Add a follow-up", rendered=True)
            if sessions() != {sid}:
                raise AssertionError("Lost session on /" + name)
            observed[name] = "home"
        os.write(master, b"\x12")
        prompts = wait_for(b"Enter restore draft", rendered=True)
        if b"Prompt history" not in prompts or b"/mcps" not in prompts:
            raise AssertionError("Prompt history lost a previous command")
        os.write(master, b"\x1b")
        wait_for(b"Add a follow-up", rendered=True)
        os.write(master, b"/find Stored memories\r")
        results = wait_for(b"search: Stored memories", rendered=True)
        if b"2/2" not in results or b"Stored memories: 0" not in results:
            raise AssertionError("Missing repeated transcript matches")
        os.write(master, b"\x1b[B")
        wait_for(b"1/2", rendered=True)
        os.write(master, b"[")
        wait_for(b"bad pattern", rendered=True)
        os.write(master, b"\x1b")
        wait_for(b"Add a follow-up", rendered=True, absent=(b"search:", b"bad pattern"))
        observed["find"] = "find"
        for name in ("delete", "reconcile"):
            os.write(master, b"/" + name.encode() + b"\r")
            page = wait_for(b"y confirm", rendered=True)
            if sid.encode() not in page:
                raise AssertionError("Confirmation not scoped to current session")
            os.write(master, b"\x1b")
            wait_for(b"Operation cancelled", rendered=True)
            if sessions() != {sid}:
                raise AssertionError("Cancelled command changed session membership")
            observed[name] = name
        os.write(master, b"/compact --snapshot\r")
        wait_for(b"Nothing to compact yet.", rendered=True)
        os.write(master, b"\x1b")
        wait_for(b"Add a follow-up", rendered=True)
        observed["compact"] = "compact"
        if server.requests:
            raise AssertionError("Local commands reached the model")
        server.nonstream_text = "SyntheticIndependentAnswer"
        for name in ("btw", "recap", "summarize"):
            text = "/btw What is the side note?" if name == "btw" else "/" + name
            os.write(master, text.encode() + b"\r")
            wait_for(b"SyntheticIndependentAnswer", rendered=True)
            os.write(master, b"\x1b")
            wait_for(b"Add a follow-up", rendered=True)
            observed[name] = "btw" if name == "btw" else "recap"
        del server.nonstream_text
        for name in ("rewind", "undo"):
            os.write(master, f"/{name}\r".encode())
            wait_for(b"No previous completed turn.", rendered=True)
            os.write(master, b"\x1b")
            wait_for(b"Add a follow-up", rendered=True, absent=(b"No previous completed turn.",))
            observed[name] = "rewind"
        for name in sorted(names - observed.keys() - {"new", "clear", "quit", "exit", "fork", "recover"}):
            command = b"/" + name.encode()
            # A second rejected command can leave exactly the same cells.
            # Observe the draft before Enter so each refusal is witnessed.
            os.write(master, b"\x1b[200~" + command + b"\x1b[201~")
            wait_for(command, rendered=True)
            os.write(master, b"\r")
            wait_for(b"Unsupported", rendered=True)
            observed[name] = "unsupported"
        os.write(master, b"/tools\r")
        wait_for(b"update_plan")
        wait_for(b"Add a follow-up", rendered=True)
        questions = [r["messages"][-1]["content"] for r in server.requests if not r.get("stream")]
        if (len(server.requests) != 3 or len(questions) != 3 or questions[0] != "What is the side note?" or
                not all("Summarize progress" in q and "No background tasks." in q for q in questions[1:])):
            raise AssertionError("Unexpected model traffic from slash commands")
        os.write(master, b"\x1b[200~" + QUESTION.encode() + b"\x1b[201~\r")
        wait_for(CHUNKS[0].encode())
        wait_for(b"Add a follow-up", rendered=True)
        fresh("fork")
        observed["fork"] = "fork"
        wait_for(CHUNKS[0].encode(), rendered=True)
        fresh("recover")
        observed["recover"] = "recover"
        wait_for(b"Review session ", rendered=True)
        os.write(master, b"\x03")
        wait_for(b"Type a message", rendered=True)
        fresh("clear")
        quit_session("exit")
        # Interactive --continue also selects empty sessions, including the
        # one /clear just created. Verify the original conversation by ID.
        interact(client, workspace, env, "--fullscreen", "resume", session_id=sid)
        pending.clear()
        consumed.clear()
        proc = subprocess.Popen([client], cwd=workspace, env=env, stdin=slave, stdout=slave, stderr=slave)
        wait_for(b"mock/gpt")
        fresh("new")
        quit_session("quit")
    finally:
        if proc is not None and proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)
        os.close(master)
        os.close(slave)
    if len([r for r in server.requests if r.get("stream") is True]) != 1:
        raise AssertionError("Expected one generation from ordinary input")
    if names != observed.keys():
        raise AssertionError("Incomplete slash command observations")
    unsupported = sorted(name for name, status in observed.items() if status == "unsupported")
    print(len(unsupported), "unsupported local names blocked,", len(names) - len(unsupported), "actions and ACP /tools passed")
    return dict(names=sorted(names), unsupported=unsupported, observed=observed)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("client", type=Path)
    parser.add_argument("trace", type=Path, nargs="?")
    parser.add_argument("--ktui-screen", action="store_true", help="read synchronized K terminal frames directly")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="Aster 命令 ") as tmp, \
            ThreadingHTTPServer(("127.0.0.1", 0), Model) as model:
        model.requests = []
        work = Path(tmp).resolve()
        environment = test_environment(work, model.server_port)
        acl = Path(environment["ASTER_CONFIG"])
        source = acl.read_text(encoding="utf-8")
        acl.write_text(source.replace('  models "gpt" {',
                                      '  models "alt" { reasoning_control = { mode = "effort", levels = ["low", "high"] } }\n'
                                      '  models "gpt" {'), encoding="utf-8", newline="\n")
        environment.update(TERM="xterm-256color", LANG="en_US.UTF-8")
        threading.Thread(target=model.serve_forever, daemon=True).start()
        try:
            result = check(args.client.resolve(strict=True), work, environment, model, args.ktui_screen)
            if args.trace:
                with args.trace.open("x", encoding="utf-8") as trace:
                    json.dump(result, trace, ensure_ascii=False)
        finally:
            model.shutdown()
