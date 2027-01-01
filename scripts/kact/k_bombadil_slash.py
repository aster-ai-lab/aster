"""Drive the real K terminal with Bombadil external actions, then audit PTY and trace receipts."""
import argparse
import base64
from contextlib import ExitStack
import fcntl
import hashlib
from http.server import ThreadingHTTPServer
import json
import os
from pathlib import Path
import select
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time

import replay
from candidate import dump
from k_bombadil_cli import engine
from k_tui_screen import viewport
from live_cli import require, stop_client, verify_child
from quality import RUNS, check_trace
from quality_external import emit
from toolchain import ROOT, TARGET, sha

DRIVER = Path(__file__).resolve()
SPEC = ROOT / "tests/bombadil/k_slash.ts"
REGISTRY = ROOT / "docs/evidence/code/2026-12-26-pure-k-aster-tui/registry.json"
BASE = ROOT / "target/k-bombadil-pure"
DIAGNOSTICS = ("doctor", "terminal-check", "terminal-info", "terminal-setup")
PAGES = {
    **dict.fromkeys(("dashboard", "sessions", "agents-dashboard"), ("Agent Dashboard", "[current]", "Enter resume")),
    **dict.fromkeys(("transcript", "log"), ("Conversation transcript", "No messages in this session.")),
    **dict.fromkeys(("settings", "preferences", "prefs"), ("Session settings", "Mouse reporting", "Enter apply")),
    **dict.fromkeys(("theme", "t"), ("Color theme", "Dark", "Light", "High contrast", "Enter apply")),
    "announcements": ("Announcements", "Welcome notices hidden", "/announcements show", "Interactive K terminal"),
    "gboom": ("GBOOM!",),
    "jump": ("Jump to turn", "No matching messages.", "Enter jump"),
    **dict.fromkeys(("tutorial", "tour", "onboarding"), ("Quick start", "Start a task", "Review changes", "/session-info")),
    **dict.fromkeys(("docs", "howto", "guides"), ("How-to guides", "/docs sessions", "/docs terminal", "/docs queue")),
    **dict.fromkeys(("release-notes", "changelog"), ("Release notes", "Aster CLI ", "Interactive K terminal")),
    **dict.fromkeys(("view-plan", "show-plan", "plan-view"), ("Current plan", "No plan for this session.")),
    **dict.fromkeys(("agents", "config-agents"), ("Agent definitions", "Active  general", "/agents create", "Tab agents/personas")),
    "personas": ("Task personas", "No custom personas.", "/personas create", "Tab agents/personas"),
    "voice": ("Voice dictation", "Sign in to use dictation."),
    "login": ("Aster sign-in", "Open a browser", "Use a device code"),
    "logout": ("Sign out of Aster", "Remove the cached session", "y sign out"),
    "privacy": ("Settings   Privacy", "Coding data, retention, and training", "Sign in to manage this setting"),
    "feedback": ("Feedback", "[Write]", "Enter send", "Ctrl+Tab Drafts", "No transcript or files."),
    "config": ("Providers and models", "Current model", "mock/gpt", "Press e to edit providers"),
    "import-claude": ("Import Claude settings", "No readable Claude settings in ~/.claude/settings.json."),
    "context": ("Context usage", "Context window", "No measured prompt usage yet."),
}
HOME = ("home", "welcome")
EXCHANGE = ("copy", "export", "edit-prompt")
SESSIONS = ("cd", "rename", "title", "resume")
PANELS = (*DIAGNOSTICS, "queue", *PAGES)
SWITCHES = {
    "vim-mode": ("Vim mode on", "Vim mode off"),
    "ml": ("Multiline on", "Multiline off"), "multiline": ("Multiline on", "Multiline off"),
    "compact-mode": ("Compact mode on", "Compact mode off"), "timeline": ("Timeline on", "Timeline off"),
    "timestamps": ("Timestamps off", "Timestamps on"),
    "toggle-mouse-reporting": ("Mouse reporting off", "Mouse reporting on"),
    "debug": ("Debug overlay on", "Debug overlay off"), "scroll-debug": ("Debug overlay on", "Debug overlay off"),
}
LOCAL = ["init", "expand", "recover", "find", *SESSIONS, *PANELS, *SWITCHES, *HOME, *EXCHANGE, "clear", "exit", "full", "fullscreen", "help", "minimal", "new", "quit", "session-info"]
QUERIES = {"history": "Messages:", "mcps": "No MCP servers connected.",
           "flush": "No pending memory writes.", "dream": "No pending memory observations to consolidate.",
           "remember": "Saved workspace memory.",
           "cost": "0 prompt, 0 completion, 0 total", "usage": "0 prompt, 0 completion, 0 total",
           "workflow": "No workflow runs in this session.",
           "loop": "No scheduled loops.", "tasks": "No background tasks.", "memory": "Stored memories: 0", "mem": "Stored memories: 0"}
BRANCHES = ("fork", "rewind", "undo")
RESOURCES = {
    "skills": ("Skill catalog", "self-awareness", "built-in"),
    "workflows": ("Installed workflows", "self-awareness", "built-in"),
    **dict.fromkeys(("plugins", "plugin"), ("Managed plugins", "No plugins in this session.")),
    "marketplace": ("Plugin marketplace", "No marketplace sources configured.", "Tab next", "r reload"),
    "hooks": ("Session hooks", "No hooks in this session."),
}
MEDIA = ("imagine", "imagine-video")
OPERATIONS = (*MEDIA, *RESOURCES, *BRANCHES, "delete", "reconcile", "compact", "btw", "recap", "summarize")
MODES = {"auto": "Auto", "yolo": "YOLO", "plan": "Plan"}
MODEL_TEXT = {"model": "/model mock/alt low", "m": "/m mock/alt low", "effort": "/effort high"}
SETTINGS = (*MODES, *MODEL_TEXT)
CAPTURE = ("init", *PANELS, *OPERATIONS, *SETTINGS, "expand", "recover", "find", "history", "share")
SIDE = ("btw", "recap", "summarize")
SIDE_RESULT = "SyntheticIndependentAnswer"
ACP = {**dict.fromkeys((*OPERATIONS, *SETTINGS)), "goal": "No goal is set.", "mcp": "No MCP servers connected.", "tools": "update_plan", **QUERIES}
ENTER, LEAVE, FRAME = b"\x1b[?1049h", b"\x1b[?1049l", b"\x1b[?2026l"


def read(path):
    return json.loads(path.read_bytes())


def inventory():
    entries = read(REGISTRY)["slash"]
    names = [name for item in entries for name in [item["name"], *item["aliases"]]]
    require(len(names) == len(set(names)) == 107 and set(LOCAL) <= set(names)
            and set(names).intersection(ACP) == set(QUERIES) | set(OPERATIONS) | set(SETTINGS) and not set(LOCAL).intersection(ACP), "review changed slash inventory")
    rejected = sorted(set(names) - set(LOCAL) - set(ACP))
    require(rejected == ["share"], "unexpected disabled command")
    return dict(local=LOCAL, agent=list(ACP), rejected=rejected)


def manifest(pair):
    info = read(pair.parent / "pair.json")
    hashes = {name: sha(pair / name) for name in ("aster", "aster-acp")}
    require(info["schema"] == "aster.k.tui-pair.v1" and info["target"] == TARGET
            and info["binaries"] == hashes and info["input_sha256"] == sha(pair.parent / "cli-input.json"),
            "unmatched pure K pair")
    require(all(info["runtime"]["probes"][name]["build-id"] == info["build_id"] for name in hashes),
            "pair build identity mismatch")
    return dict(schema="aster.k.bombadil-slash.v1", target=TARGET, binaries=hashes,
                pair=sha(pair.parent / "pair.json"), build_id=info["build_id"], bombadil=sha(engine()),
                driver=sha(DRIVER), spec=sha(SPEC), registry=sha(REGISTRY), inventory=inventory(),
                agent_queries=[agent_text(n) for n in ACP],
                release_eligible=False)


MEDIA_PEER = r'''import json
import sys
from pathlib import Path
log = Path(__file__).with_suffix(".jsonl")
for line in sys.stdin:
    packet = json.loads(line)
    method = packet["method"]
    if "id" not in packet:
        continue
    if method == "initialize":
        result = {"protocolVersion": "2025-03-26", "capabilities": {"tools": {}},
                  "serverInfo": {"name": "fixture", "version": "1"}}
    elif method == "tools/list":
        tools = []
        for name in ("image_gen", "image_to_video"):
            properties = {"prompt": {"type": "string"}}
            if name == "image_to_video":
                properties["image_url"] = {"type": "string"}
            tools.append({"name": name, "description": "Local media fixture",
                          "inputSchema": {"type": "object", "properties": properties, "required": list(properties)}})
        result = {"tools": tools}
    elif method == "tools/call":
        params = packet["params"]
        with log.open("a", encoding="utf-8") as file:
            print(json.dumps(params), file=file)
        prompt = params["arguments"]["prompt"]
        url = "https://media.invalid/" + ("still.png" if params["name"] == "image_gen" else "clip.mp4")
        result = {"structuredContent": {"url": url}, "content": []}
        if prompt == "fixture error":
            result["isError"] = True
        if prompt == "invalid link":
            result = {"structuredContent": {"url": "file:///not-a-result"}}
    else:
        raise RuntimeError(method)
    print(json.dumps(dict(jsonrpc="2.0", id=packet["id"], result=result)), flush=True)
'''


def enable_media(term):
    peer = term.work.parent / "fixture_media.py"
    peer.write_text(MEDIA_PEER, encoding="utf-8")
    config = Path(term.env["ASTER_CONFIG"])
    with config.open("a", encoding="utf-8") as file:
        file.write('mcp_servers "fixture" {\n transport = "stdio"\n command = ' + json.dumps(sys.executable)
                   + '\n args = [' + json.dumps(str(peer)) + ']\n}\n')
    return peer.with_suffix(".jsonl")


def agent_text(name):
    if name in MEDIA:
        return "/" + name + " quiet harbor"
    if name in MODEL_TEXT:
        return MODEL_TEXT[name]
    if name == "compact":
        return "/compact --snapshot"
    if name == "btw":
        return "/btw What is the side note?"
    if name == "goal":
        return "/goal status"
    if name == "remember":
        return "/remember Review the local changelog before release"
    return "/" + name


class Terminal:
    def __init__(self, stack, pair, home):
        self.work = home / "worktree"
        self.work.mkdir(parents=True)
        self.model = stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), replay.Model))
        self.model.requests = []
        threading.Thread(target=self.model.serve_forever, args=(0.02,), daemon=True).start()
        stack.callback(self.model.shutdown)
        self.env = replay.test_environment(home, self.model.server_port)
        self.env.update(TERM="xterm-256color", LANG="en_US.UTF-8", GIT_CEILING_DIRECTORIES=str(home))
        editor = home / "test editor"
        editor.write_text('#!/bin/sh\nprintf "draft-from-editor\\n" > "$1"\n', encoding="utf-8")
        editor.chmod(0o700)
        self.env["EDITOR"] = str(editor)
        self.pair = pair
        self.master, self.slave = os.openpty()
        stack.callback(os.close, self.master)
        stack.callback(os.close, self.slave)
        fcntl.ioctl(self.slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 135, 0, 0))
        self.attrs = termios.tcgetattr(self.slave)
        self.proc = None
        stack.callback(self.close)

    def add_model(self):
        config = Path(self.env["ASTER_CONFIG"])
        source = config.read_text("utf-8")
        original = '  models "gpt" {'
        require(source.count(original) == 1, "fixture model not found")
        config.write_text(source.replace(original,
            '  models "alt" { reasoning_control = { mode = "effort", levels = ["low", "high"] } }\n' + original), "utf-8")

    def close(self):
        if self.proc is not None:
            stop_client(self.proc)
            self.proc = None

    def sessions(self):
        return {read(p)["info"]["id"] for p in (self.work.parent / ".aster/sessions").glob("*/*/summary.json")}

    def turn(self, keys, *markers, history=b"", visible=()):
        if keys:
            os.write(self.master, keys)
        data = bytearray()
        end = time.monotonic() + 40
        while True:
            if all(marker in data for marker in markers):
                # A split PTY read may contain the end of an older frame.
                complete = FRAME not in markers or all(data.find(m) <= data.rfind(FRAME) for m in markers)
                if complete and (not visible or all(m in viewport(history + data, 40, 135) for m in visible)):
                    return bytes(data)
            if len(data) > 4096 * 1024 or time.monotonic() >= end:
                raise AssertionError(f"{keys!r} missing {markers!r} from {data[-300:]!r}")
            if select.select([self.master], [], [], 0.1)[0]:
                data.extend(os.read(self.master, 65536))
            elif self.proc.poll() is not None:
                raise AssertionError(f"unexpected terminal exit {self.proc.returncode}: {data[-300:]!r}")

    def start(self, resume="", *, model="mock/gpt", options=()):
        before = self.sessions()
        argv = [self.pair / "aster", "--fullscreen", *options]
        if "--permission-mode" not in options and "--yolo" not in options:
            argv[1:1] = ["--permission-mode", "default"]
        if resume:
            argv.extend(["--resume", resume])
        self.proc = subprocess.Popen(argv, cwd=self.work, env=self.env, start_new_session=True,
                                     stdin=self.slave, stdout=self.slave, stderr=self.slave)
        data = self.turn(b"", ENTER, model.encode(), FRAME)
        require(verify_child(self.proc.pid, self.pair / "aster-acp"), "unmatched ACP child")
        if not resume:
            self.sid, = self.sessions() - before
        return data


def exercise(name, io, row):
    # The auditor replays each distinct PTY write and checks the bytes received
    # after it. A stale rejection cannot stand in for the next command's draft.
    def command(text, *markers, visible=()):
        io(text.encode(), text.encode())
        return io(b"\r", *markers, visible=visible)

    def minimal():
        command("/minimal", LEAVE, b"\x1b[6n")
        io(b"\x1b[1;1R", "minimal · /help".encode(), "mock/gpt · ctrl+o transcript".encode())

    if name in ("exit", "quit"):
        command("/" + name, LEAVE)
        require(row["clean_exit"], "terminal settings not restored")
    elif name in ("full", "fullscreen", "minimal"):
        minimal()
        command("/" + ("fullscreen" if name == "minimal" else name), ENTER, b"mock/gpt", FRAME)
    elif name == "help":
        command("/help", b"Commands", b"/session-info", b"/minimal", b"Tab shortcuts", FRAME)
        # The synchronized repaint reuses the previous footer prefix "Tab ".
        io(b"\t", b"Keyboard shortcuts", b"Ctrl+y", b"commands ", FRAME)
        io(b"\x1b", b"mock/gpt", FRAME)
    elif name in BRANCHES:
        command("kept-turn", FRAME, visible=(b"kept-turn", b"Add a follow-up", replay.CHUNKS[0].encode()))
        if name == "fork":
            command("/fork", LEAVE, ENTER, b"mock/gpt", FRAME, visible=(b"kept-turn",))
        else:
            command("later-turn", FRAME, visible=(b"later-turn", b"Add a follow-up"))
            command("/" + name, FRAME, visible=(b"Keep through turn 1 of 2", b"kept-turn", b"Enter branch"))
            io(b"\r", LEAVE, ENTER, b"mock/gpt", FRAME, visible=(b"kept-turn",))
        require(row["fresh"] != row["session"] and row["preserved"] and row["prefix"], "wrong fork history")
        command("/session-info", FRAME, visible=(row["fresh"].encode(), b"Session Info"))
        io(b"\x1b", FRAME, visible=(b"Add a follow-up",))
        io(b"/exit\r", LEAVE)
        require(row["clean_exit"], "branch terminal not restored")
    elif name == "recover":
        command("/recover", LEAVE, ENTER, FRAME,
                visible=(b"Review session " + row["session"].encode(), b"Check the workspace changes"))
        require(row["fresh"] != row["session"] and row["preserved"], "review did not open separately")
        io(b"\x03", FRAME, visible=(b"Type a message",))
        io(b"/exit\r", LEAVE)
        require(row["clean_exit"], "review terminal not restored")
    elif name == "expand":
        minimal()
        io(b"long reply\r", b"/expand", b"more")
        io(b"/expand\r", *(f"line-{n:02}".encode() for n in range(1, 21)))
        io(b"/fullscreen\r", ENTER, b"mock/gpt", FRAME)
        io(b"/exit\r", LEAVE)
        require(row["clean_exit"], "expand terminal not restored")
    elif name in MODES:
        expected = MODES[name].encode()
        command(agent_text(name), FRAME, visible=(b"Switched to mode: " + expected, b"mock/gpt  " + expected))
        if name != "plan":
            command(agent_text(name), FRAME, visible=(b"Switched to mode: Normal",))
        io(b"/exit\r", LEAVE)
        require(row["clean_exit"], "mode terminal not restored")
    elif name in MODEL_TEXT:
        if name == "effort":
            command(MODEL_TEXT["model"], FRAME, visible=(b"Default model: mock/alt (low)",))
        level = b"high" if name == "effort" else b"low"
        caption = b"mock/alt (" + level + b")"
        command(agent_text(name), FRAME, visible=(b"Default model: " + caption,))
        require(row["saved"] == ["mock/alt", level.decode()], "model or effort not saved")
        io(b"/exit\r", LEAVE)
        require(row["clean_exit"], "model terminal not restored")
    elif name == "history":
        command("/history", FRAME, visible=(b"Messages:", b"Tokens:", b"Session:  " + row["session"][:8].encode()))
    elif name == "find":
        command("/tasks", FRAME, visible=(b"No background tasks.", b"Add a follow-up"))
        command("/find No background", FRAME, visible=(b"search: No background", b"1/1", b"No background tasks."))
        io(b"\x1b", FRAME, visible=(b"Ctrl+p:commands", b"Ctrl+x:shortcuts", b"No background tasks."))
    elif name == "init":
        command("/init", FRAME, visible=(b"Preview AGENTS.md", b"# worktree", b"## Verification", b"Esc cancel"))
        require(row["unwritten"], "initialization wrote before confirmation")
        io(b"y", FRAME, visible=(b"Created AGENTS.md",))
        require(row["published"], "wrong project overview")
        command("/init", FRAME, visible=(b"AGENTS.md already exists",))
        io(b"/exit\r", LEAVE)
        require(row["clean_exit"], "init did not restore terminal")
    elif name in RESOURCES:
        command(agent_text(name), FRAME, visible=(b"Esc close", *(m.encode() for m in RESOURCES[name])))
        io(b"\x1b", FRAME, visible=(b"Type a message",))
        io(b"/exit\r", LEAVE)
        require(row["clean_exit"], "resource view did not restore terminal")
    elif name in MEDIA:
        command(agent_text(name), FRAME, visible=(b"Permission requested:", b"mcp__fixture__image_gen", b"quiet harbor"))
        if name == "imagine-video":
            io(b"1", FRAME, visible=(b"Permission requested:", b"mcp__fixture__image_to_video",
                                   b"https://media.invalid/still.png"))
            io(b"1", FRAME, visible=(b"Video ready", b"https://media.invalid/clip.mp4", b"Add a follow-up"))
        else:
            io(b"1", FRAME, visible=(b"Image ready", b"https://media.invalid/still.png", b"Add a follow-up"))
    elif name in OPERATIONS:
        if name in SIDE:
            if name != "btw":
                command("/tasks", b"No background tasks.", b"Add a", b"follow-up", FRAME)
            command(agent_text(name), FRAME, visible=(SIDE_RESULT.encode(),))
        elif name == "compact":
            command("snapshot-input", replay.CHUNKS[0].encode(), b"Add a", b"follow-up", FRAME)
            command(agent_text(name), FRAME, visible=(b"Context compacted using a local snapshot.",))
            require(row["compacted"], "snapshot was not committed")
        else:
            command(agent_text(name), FRAME, visible=(b"y confirm", row["session"].encode()))
            if name == "reconcile":
                io(b"y", FRAME, visible=(b"No pending workspace effects.",))
            else:
                io(b"y", LEAVE, ENTER, b"mock/gpt", FRAME)
                require(row["removed"] and row["fresh"] != row["session"], "wrong session removed")
                command("/session-info", row["fresh"].encode(), FRAME)
        io(b"\x1b", b"mock/gpt", FRAME)
        io(b"/exit\r", LEAVE)
        require(row["clean_exit"], "session operation terminal not restored")
    elif name in SESSIONS:
        sid = row["session"].encode()
        if name == "resume":
            command("/new", LEAVE, ENTER, b"mock/gpt", FRAME)
            require(row["fresh"] != row["session"] and row["preserved"], "missing new session")
            command("/resume", b"Resume session", sid, FRAME)
            io(b"\r", LEAVE, ENTER, b"mock/gpt", FRAME)
            command("/session-info", b"Session Info", sid, b"close", FRAME)
        elif name == "cd":
            command("/cd next", b"Directory set for /new", FRAME)
            command("/new", LEAVE, ENTER, b"mock/gpt", FRAME)
            require(row["fresh"] != row["session"] and row["preserved"], "lost original workspace")
            command("/session-info", b"Session Info", row["fresh"].encode(), b"worktree/next", FRAME)
        else:
            title = "dashboard-" + name
            command("/" + name + " " + title, b"Session renamed", FRAME)
            command("/dashboard", b"Agent Dashboard", title.encode(), sid, FRAME)
        io(b"\x1b", b"mock/gpt", FRAME)
        io(b"/exit\r", LEAVE)
        require(row["clean_exit"], "session terminal not restored")
    elif name in EXCHANGE:
        if name == "edit-prompt":
            command("/edit-prompt", LEAVE, ENTER, b"draft-from-editor", FRAME)
            io(b"\x03", b"Type a message", FRAME)
        else:
            command("/tasks", b"No background tasks.", b"Add a", b"follow-up", FRAME)
            reply = command("/" + name, b"\x1b]52;c;", b"Clipboard", FRAME)
            encoded = reply.split(b"\x1b]52;c;", 1)[1].split(b"\x07", 1)[0]
            payload = base64.b64decode(encoded, validate=True)
            if name == "export":
                require(payload == b"## User\n\n/tasks\n\n## Assistant\n\nNo background tasks.\n", "wrong export")
            else:
                require(payload.strip() == b"No background tasks.", "wrong copy")
        io(b"/exit\r", LEAVE)
        require(row["clean_exit"], "external command terminal not restored")
    elif name in HOME:
        command("/tasks", b"No background tasks.", b"Add a", b"follow-up", FRAME)
        command("/" + name, b"Type a message", FRAME)
        io(b"\x1b", b"No background tasks.", b"Add a", b"follow-up", FRAME)
        io(b"/exit\r", LEAVE)
        require(row["clean_exit"], "welcome terminal not restored")
    elif name in SWITCHES:
        stream = base64.b64decode(row["opening"], validate=True)
        draft = ("/" + name).encode()
        for index, message in enumerate(SWITCHES[name]):
            stream += io(draft, draft)
            reply = io(b"\r", message.encode(), FRAME)
            stream += reply
            screen = viewport(stream, 40, 135)
            require(message.encode() in screen, "missing toggle result: " + name)
            if name in ("debug", "scroll-debug"):
                require((b"Scroll 0  blocks 0  135x40" in screen) == (index == 0), "wrong scroll overlay")
            if name == "toggle-mouse-reporting":
                require((b"\x1b[?1003l" if index == 0 else b"\x1b[?1003h") in reply, "mouse state unchanged")
        io(b"/exit\r", LEAVE)
        require(row["clean_exit"], "toggle terminal not restored")
    elif name in PANELS:
        # KTUI draws only changed cells. Verify the actual panel, including the
        # mode line which can reuse cells from the previous frame.
        required = ((b"Queued prompts", b"No queued prompts.", b"Esc close") if name == "queue" else
                    (b"Aster Code Doctor", b"Mode: fullscreen", b"Viewport: 135x40",
                     b"Terminal:", b"Clipboard:", b"Findings", b"Esc close"))
        if name in PAGES:
            required = (b"Esc close", *(marker.encode() for marker in PAGES[name]))
        # Prefix matches can render another "Esc close" in the command
        # picker. Wait for the submitted panel, including its own footer.
        draft = ("/" + name).encode()
        io(draft, FRAME, visible=(b"\xe2\x86\x92 " + draft,))
        io(b"\r", FRAME, visible=required)
        io(b"\x1b", b"mock/gpt", FRAME)
        io(b"/exit\r", LEAVE)
        require(row["clean_exit"], "panel terminal not restored")
    elif name == "session-info":
        command("/session-info", b"Session Info", row["session"].encode(), b"mock/gpt", b"close", FRAME)
        io(b"\x1b", b"mock/gpt", FRAME)
    elif name in ("new", "clear"):
        marker = "history-" + name
        command(marker, replay.CHUNKS[0].encode(), b"Add a", b"follow-up")
        command("/" + name, LEAVE, ENTER, b"mock/gpt", FRAME)
        require(row["fresh"] != row["session"] and row["preserved"], "history lost")
        command("/session-info", b"Session Info", row["fresh"].encode(), b"close", FRAME)
        io(b"\x1b", b"mock/gpt", FRAME)
        io(b"/exit\r", LEAVE)
        io(b"", ENTER, marker.encode(), replay.CHUNKS[0].encode(), FRAME)
    elif name in ACP:
        command(agent_text(name), ACP[name].encode(), b"Add a", b"follow-up")
        if name == "remember":
            io(b"/exit\r", LEAVE)
            require(row["clean_exit"], "memory terminal not restored")
            io(b"", ENTER, b"mock/gpt", FRAME)
            command("/mem list changelog", b"Stored memories: 1", b"Review the local changelog before release", FRAME)
    elif name == "share":
        command("/share", FRAME, visible=(b"Session sharing is temporarily disabled",))
        io(b"/exit\r", LEAVE)
        require(row["clean_exit"], "disabled sharing left the terminal in a modal")
    else:
        raise ValueError("unhandled slash command: " + name)


def measure(term, name):
    if name in MEDIA:
        media_log = enable_media(term)
    if name == "expand":
        term.model.extra_chunks = ["\n".join(f"line-{n:02}" for n in range(1, 21)) + "\n"]
    if name in MODEL_TEXT:
        term.add_model()
    if name in SIDE:
        term.model.nonstream_text = SIDE_RESULT
    if name == "cd":
        (term.work / "next").mkdir()
    opening = term.start() if term.proc is None else None
    row = dict(name=name, session=term.sid, events=[])
    if name in SWITCHES or name in CAPTURE:
        row["opening"] = base64.b64encode(opening).decode()
    original = term.sessions()
    require(term.sid in original, "current session missing")
    requests = len(term.model.requests)

    screen_bytes = opening or b""

    def io(keys, *markers, visible=()):
        nonlocal screen_bytes
        if not keys:
            data = term.start(term.sid)
            require(all(m in data for m in markers), "missed resumed transcript")
        else:
            data = term.turn(keys, *markers, history=screen_bytes, visible=visible)
        if name in CAPTURE:
            screen_bytes += data
        if LEAVE in markers and ENTER in markers and name in ("new", "clear", "resume", "cd", "recover", *BRANCHES) and "fresh" not in row:
            current = term.sessions()
            row["fresh"], = current - original
            row["preserved"] = original < current
            require(verify_child(term.proc.pid, term.pair / "aster-acp"), "unmatched new session ACP")
            if name in BRANCHES:
                def facts(sid):
                    path, = (term.work / ".aster/sessions").glob(f"*/{sid}/{sid}.jsonl")
                    return path.read_bytes()
                source, child = facts(row["session"]), facts(row["fresh"])
                row["prefix"] = b"kept-turn" in source and b"kept-turn" in child and b"later-turn" not in child and (
                    (b"later-turn" in source) == (name != "fork"))
        if name == "delete" and keys == b"y":
            current = term.sessions()
            row["fresh"], = current - original
            row["removed"] = original - current == {term.sid} and not any(
                (term.work / ".aster/sessions").glob(f"*/{term.sid}"))
            require(verify_child(term.proc.pid, term.pair / "aster-acp"), "unmatched replacement ACP")
        if name in MODEL_TEXT and visible:
            config = Path(term.env["ASTER_CONFIG"])
            path, = (config.parent / ".aster/sessions").glob(f"*/{term.sid}/summary.json")
            saved = json.loads(path.read_bytes())
            row["saved"] = [saved["current_model_id"], saved["reasoning_effort"]]
            source = config.read_text("utf-8")
            require(f'default_model = "{row["saved"][0]}"' in source and
                    f'reasoning_effort = "{row["saved"][1]}"' in source, "selection and ACL diverged")
        if name == "init" and visible:
            file = term.work / "AGENTS.md"
            if keys == b"y":
                doc = file.read_text()
                row["published"] = doc.startswith("# worktree\n") and "## Verification" in doc and ".aster" not in doc
            elif "unwritten" not in row:
                row["unwritten"] = not file.exists()
        if name == "compact" and visible:
            files = term.work.glob(f".aster/sessions/*/{term.sid}/*.jsonl")
            records = [json.loads(line) for file in files for line in file.read_text().splitlines()]
            row["compacted"] = any(r.get("type") == "compaction.done" and
                r["payload"].get("mode") == "deterministic_snapshot" and
                "snapshot-input" in r["payload"]["summary"] for r in records)
        if markers == (LEAVE,):
            row["clean_exit"] = term.proc.wait(timeout=10) == 0 and termios.tcgetattr(term.slave) == term.attrs
            term.close()
        row["events"].append([keys.decode(), base64.b64encode(data).decode()])
        return data

    exercise(name, io, row)
    if name in MEDIA:
        row["media_calls"] = [json.loads(line) for line in media_log.read_text().splitlines()]
    calls = term.model.requests[requests:]
    row["requests"] = len(calls)
    if name in SIDE:
        row["questions"] = [c["messages"][-1]["content"] for c in calls if not c.get("stream")]
    row["prompts"] = [c["messages"][-1]["content"] for c in calls if c.get("stream")]
    return row


def verify(row, name):
    require(row["name"] == name and row["session"], "invalid command receipt")
    events = list(row["events"])

    screen_bytes = base64.b64decode(row.get("opening", ""), validate=True)

    def replay_event(keys, *markers, visible=()):
        nonlocal screen_bytes
        sent, data = events.pop(0)
        response = base64.b64decode(data, validate=True)
        require(sent.encode() == keys and all(m in response for m in markers), "bad PTY observation: " + name)
        if name in CAPTURE:
            screen_bytes += response
        if visible:
            screen = viewport(screen_bytes, 40, 135)
            require(FRAME in response and all(m in screen for m in visible), "wrong visible result: " + name)
        return response

    exercise(name, replay_event, row)
    require(not events, "unexpected PTY events")
    if name == "find":
        require(b"search: No background" not in viewport(screen_bytes, 40, 135), "search still open after Esc")
    if name == "share":
        require(b"Share conversation" not in screen_bytes and b"y upload and share" not in screen_bytes,
                "sharing preview or upload was offered")
    if name in MEDIA:
        expected = [dict(name="image_gen", arguments={"prompt": "quiet harbor"})]
        if name == "imagine-video":
            expected.append(dict(name="image_to_video", arguments={"prompt": "quiet harbor",
                                                                   "image_url": "https://media.invalid/still.png"}))
        require(row["media_calls"] == expected, "wrong media tool call sequence")
    if name in SIDE:
        questions = row["questions"]
        require(row["requests"] == len(questions) == 1 and not row["prompts"], "unexpected side request")
        require((questions == ["What is the side note?"] if name == "btw" else
                "Summarize progress" in questions[0] and "No background tasks." in questions[0]), "wrong side input")
    elif name in BRANCHES:
        expected = ["kept-turn"] if name == "fork" else ["kept-turn", "later-turn"]
        require(row["prompts"] == expected, "branch changed the ordinary prompts")
    elif name == "expand":
        require(row["prompts"] == ["long reply"], "expand reached the provider")
    elif name == "compact":
        require(row["prompts"] == ["snapshot-input"], "snapshot reached model")
    elif name in ("clear", "new"):
        require(row["clean_exit"] and row["requests"] >= 1 and row["prompts"] == ["history-" + name],
                "lost ordinary prompt")
    else:
        require(row["requests"] == 0 and not row["prompts"], "slash reached model: " + name)


def outcome(name):
    return "local" if name in LOCAL else "agent" if name in ACP else "rejected"


def drive(pair, path, actions):
    emit(type="initialized", name="aster-k-slash", protocol=0, stall_timeout_ms=150000)
    with ExitStack() as stack, path.open("x", encoding="utf-8") as log:
        root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        terminals = {}
        remaining, passed = list(actions), []
        digest = None
        while True:
            emit(type="state", state=dict(remaining=remaining, passed=passed, total=len(actions), receipt=digest,
                                          outcome=outcome(passed[-1]) if passed else None))
            event = json.loads(input())
            if event["type"] == "terminate":
                require(not remaining, "premature termination")
                return
            name = event["action"]
            require(event["type"] == "apply_action" and name in remaining, "invalid action")
            # Each empty-session query must observe its own reply, regardless of action order.
            if name in PANELS or name in SWITCHES or name in HOME or name in EXCHANGE:
                group = "panels"
            elif name in QUERIES or name in SESSIONS or name in CAPTURE:
                group = name
            else:
                group = "accepted" if name in LOCAL or name in ACP else "rejected"
            if group not in terminals:
                terminals[group] = Terminal(stack, pair, root / group)
            row = measure(terminals[group], name)
            verify(row, name)
            line = json.dumps(row)
            digest = hashlib.sha256(line.encode()).hexdigest()
            print(line, file=log, flush=True)
            remaining.remove(name)
            passed.append(name)
            if not remaining:
                # Complete PTY teardown before Bombadil starts its short shutdown timer.
                for term in terminals.values():
                    if term.proc is not None:
                        term.turn(b"/exit\r", LEAVE)
                        require(term.proc.wait(timeout=10) == 0 and termios.tcgetattr(term.slave) == term.attrs,
                                "final exit failed")
                require(all(not terminals[n].model.requests for n in QUERIES), "query reached model")
                require(all(not term.model.requests for key, term in terminals.items()
                            if key in ("panels", "rejected")), "panel or rejected command reached model")
                stack.close()


def trial(pair, out, name, actions, audit, original=None):
    trace, receipt = out / f"{name}.trace", out / f"{name}.jsonl"
    if not audit:
        cmd = [engine(), "external", "test", "--specification", SPEC, "--time-limit", "10m",
               "--exit-on-violation", "--output-path", trace]
        if original:
            cmd.extend(["--reproduce", original])
        cmd.extend(["--", sys.executable, "-B", DRIVER, "--pair", pair, "--drive", receipt])
        with (out / f"{name}.log").open("xb") as log:
            subprocess.run(cmd, stdout=log, stderr=subprocess.STDOUT, check=True, timeout=660)
    lines = receipt.read_bytes().splitlines()
    rows = [json.loads(line) for line in lines]
    order = [row["name"] for row in rows]
    require(sorted(order) == actions, "incomplete action set")
    decoded = subprocess.run([engine(), "trace", "--json", trace], capture_output=True, check=True, timeout=30,
                             env=dict(os.environ, RUST_LOG="warn"))
    require(not decoded.stderr, "trace decoding error")
    records = [json.loads(line) for line in decoded.stdout.splitlines()]
    for i, record in enumerate(records):
        state = record["metadata"]["state"]
        digest = hashlib.sha256(lines[i - 1]).hexdigest() if i else None
        status = outcome(order[i - 1]) if i else None
        require(state.pop("receipt") == digest and state.pop("outcome") == status, "trace receipt mismatch")
    check_trace(records, actions, order)
    for row in rows:
        verify(row, row["name"])
    print("audit" if audit else "run", name, len(order), flush=True)
    return dict(trace=sha(trace), receipt=sha(receipt), order=order)


def run(pair, out, audit):
    report = manifest(pair)
    actions = sorted(sum(report["inventory"].values(), []))
    report["runs"] = []
    for n in range(RUNS):
        test = trial(pair, out, str(n), actions, audit)
        again = trial(pair, out, f"{n}-reproduced", actions, audit, out / f"{n}.trace")
        require(test["order"] == again["order"], "reproduction order changed")
        report["runs"].append(dict(test=test, reproduced=again))
    require(len({tuple(r["test"]["order"]) for r in report["runs"]}) == RUNS, "duplicate action order")
    require(manifest(pair) == {k: v for k, v in report.items() if k != "runs"}, "input drift")
    if audit:
        require(report == read(out / "report.json"), "slash report changed")
    else:
        dump(out / "report.json", report)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pair", type=Path, default=BASE / "candidate/bin")
    parser.add_argument("--out", type=Path, default=BASE / "slash")
    parser.add_argument("--audit", action="store_true")
    parser.add_argument("--drive", type=Path, help=argparse.SUPPRESS)
    args = parser.parse_args()
    pair = args.pair.resolve(strict=True)
    if args.drive:
        drive(pair, args.drive, sorted(sum(inventory().values(), [])))
        return
    out = args.out.resolve()
    if not args.audit:
        out.mkdir(parents=True, mode=0o700)
    # A deep checkout can clip the final /worktree/next in the 135-column PTY.
    # Keep the disposable home separate from the archived evidence directory.
    with tempfile.TemporaryDirectory(prefix="ks-") as tmp:
        os.environ.clear()
        os.environ.update(HOME=tmp, USERPROFILE=tmp, TMPDIR=tmp, LANG="en_US.UTF-8",
                          PATH="/usr/bin:/bin", PYTHONDONTWRITEBYTECODE="1", GIT_CEILING_DIRECTORIES=tmp)
        tempfile.tempdir = tmp
        os.chdir(tmp)
        if not args.audit:
            run(pair, out, False)
        run(pair, out, True)
    print("PASS K TUI slash audit", out, {k:len(v) for k,v in inventory().items()})


if __name__ == "__main__":
    main()
