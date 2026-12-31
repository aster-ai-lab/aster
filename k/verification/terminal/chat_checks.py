"""Drive the packaged K TUI and its actual adjacent ACP using disposable homes."""
import argparse
import fcntl
from http.server import ThreadingHTTPServer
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

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "scripts/kact"))
from live_cli import stop_client
from k_tui_screen import END, START, viewport
from tui_frames import build_observer
from replay import CHUNKS, Model, QUESTION, test_environment
from tool_contracts import Playback, Spec
from tui_visual import SteppedModel, observe as observe_frame


def screen_reader(folder, ktui):
    if ktui:
        return lambda stream: viewport(stream, 28, 100)
    observer = folder / "viewport"
    build_observer(Path(os.environ["TUI_ANCHOR"]), observer)

    def observe(stream):
        # The VT parser applies bytes immediately, even in the middle of a synchronized paint.
        if stream.rfind(START) > stream.rfind(END):
            return b""
        # The live answer extractor drops the rightmost 12 columns. Permission
        # mode and model identity are right-aligned, so read the entire frame.
        frame = observe_frame(observer, stream, 28, 100)
        return "\n".join(
            "".join(cell["text"] or " " for cell in row["cells"] if not cell["continuation"])
            for row in frame["rows"]
        ).encode("utf-8")

    return observe


def synchronized_frames(observer, consumed, pending, start=0):
    """A PTY read can end mid-paint or contain several complete presentations."""
    while (end := pending.find(END, start)) >= 0:
        start = end + len(END)
        yield start, observer(consumed + pending[:start])


class InterruptedModel(SteppedModel):
    def do_POST(self):
        # Exiting or sending immediately can close the first stream before we release it.
        first = not any(r.get("stream") is True for r in self.server.requests)
        try:
            super().do_POST()
        except (BrokenPipeError, ConnectionResetError):
            if not first or not self.server.observed.is_set():
                raise


def interact(client, cwd, env, mode, action, observed=None, observer=None, requests=None, *, session_id=None):
    master, slave = os.openpty()
    exiting = action in ("/quit", "/exit")
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 28, 100, 0, 0))
        attrs = termios.tcgetattr(slave)
        argv = [client, "--permission-mode", "default", mode]
        if action == "resume":
            argv.extend(["--resume", session_id] if session_id else ["--continue"])
        proc = subprocess.Popen(argv, cwd=cwd, env=env, stdin=slave, stdout=slave, stderr=slave,
                                start_new_session=True)
        pending = bytearray()
        consumed = bytearray()

        def wait_for(token, *, rendered=False, timeout=20):
            end = time.monotonic() + timeout
            inspected = 0
            while True:
                if rendered and pending:
                    # KTUI emits only changed cells, including within a word.
                    for inspected, screen in synchronized_frames(observer, consumed, pending, inspected):
                        if token in screen:
                            break
                    else:
                        screen = None
                    if screen is not None:
                        stop = inspected
                        break
                elif not rendered and token in pending:
                    stop = pending.index(token) + len(token)
                    break
                if proc.poll() is not None or time.monotonic() >= end or len(pending) > 4 * 1024 * 1024:
                    raise AssertionError(f"{mode} {action} missing {token!r}, last bytes {pending[-200:]!r}")
                if select.select([master], [], [], 0.1)[0]:
                    pending.extend(os.read(master, 65536))
            event = pending[:stop]
            consumed.extend(event)
            del pending[:stop]
            return screen if rendered else event

        try:
            if mode != "--fullscreen":
                wait_for(b"\x1b[6n")
                os.write(master, b"\x1b[1;1R")
            heading = wait_for(b"Ctrl+x" if action == "resume" else
                               b"ctrl+o transcript" if mode == "--minimal" else b"mock/gpt")
            if (b"\x1b[?1049h" in heading) != (mode == "--fullscreen") or b"mock/gpt" not in heading:
                raise AssertionError(f"Unexpected {mode} startup")
            if mode == "--fullscreen":
                if heading.rfind(b"\x1b[?2026h") <= heading.rfind(b"\x1b[?2026l"):
                    raise AssertionError("Fullscreen startup escaped the synchronized update")
                wait_for(b"\x1b[?2026l")
            if action == "resume":
                if CHUNKS[0].encode() not in heading or b"second line" not in heading:
                    raise AssertionError("Missing user or assistant replay")
            elif exiting or action in ("queue", "queue-many", "queue-now", "interject"):
                os.write(master, b"first\r")
            elif action in ("native-cr", "native-crlf"):
                newline = b"\r" if action == "native-cr" else b"\r\n"
                os.write(master, QUESTION.encode().replace(b"\n", newline))
                wait_for(b"second line", rendered=True)
                if requests:
                    raise AssertionError("The pasted line break submitted an incomplete prompt")
                os.write(master, b"\r")
            else:
                os.write(master, b"\x1b[200~" + QUESTION.encode() + b"\x1b[201~\r")
            if action in ("text", "native-cr", "native-crlf"):
                answer = wait_for(b'"K"!')
                if CHUNKS[0].encode() not in answer:
                    raise AssertionError("Missing first Unicode chunk")
            elif exiting:
                wait_for(CHUNKS[0].encode())
                os.write(master, action.encode() + b"\r")
            elif action == "interject":
                wait_for(CHUNKS[0].encode())
                os.write(master, b"correction\x1b[13;5u")
                wait_for(b"Sending now", rendered=True)
                observed.set()
                # The draft and replacement response can share an earlier terminal read.
                screen = wait_for(b"Add a follow-up", rendered=True)
                _, correction, reply = screen.partition(b"correction")
                if not correction or "".join(CHUNKS).strip().encode() not in reply:
                    raise AssertionError("Correction or replacement response missing from the transcript")
            elif action == "queue":
                # Hold the first SSE response until the queued draft has been edited.
                wait_for(CHUNKS[0].encode())
                os.write(master, b"queued\r")
                wait_for(b"1 queued", rendered=True)
                os.write(master, b"\x1b[A")
                wait_for(b"e:edit", rendered=True)
                os.write(master, b"e")
                wait_for(b"Editing queued #1", rendered=True)
                os.write(master, b" again\r")
                wait_for(b"1 queued", rendered=True)
                observed.set()
                wait_for(b"queued again")
                wait_for(b'"K"!')
            elif action in ("queue-many", "queue-now"):
                wait_for(CHUNKS[0].encode())
                for index, text in enumerate(("alpha", "bravo", "charlie"), 1):
                    os.write(master, text.encode() + b"\r")
                    wait_for(f"#{index} {text}".encode(), rendered=True)
                if sum(r.get("stream") is True for r in requests) != 1:
                    raise AssertionError("Queue drained before the first turn was released")
                os.write(master, b"\x1b[A\x1b[A")
                wait_for("› #2 bravo".encode(), rendered=True)
                if action == "queue-now":
                    os.write(master, b"\x1b[13;5u")
                    wait_for(b"Sending now", rendered=True)
                else:
                    os.write(master, b"e")
                    wait_for(b"Editing queued #2", rendered=True)
                    os.write(master, b"-changed\r")
                    wait_for(b"#2 bravo-changed", rendered=True)
                observed.set()
            elif action != "resume":
                approval = wait_for(b"dismiss")
                if b"sample/file.txt" not in approval or b"write" not in approval:
                    raise AssertionError("Missing permission details")
                if action in ("number", "number-deny"):
                    if b"1/3:select" not in approval:
                        raise AssertionError("Permission shortcuts do not match the advertised choices")
                    wait_for(b"\x1b[?2026l")
                    os.write(master, b"\x1b[200~1\x1b[201~9")
                    wait_for(b"\x1b[?2026l")
                # Enter alone must never grant an unselected permission.
                if action not in ("number", "number-deny"):
                    os.write(master, b"\r")
                os.write(master, {
                    "number": b"1",
                    "number-deny": b"3",
                    "approve": b"\x1b[B\r",
                    "reject": b"\x1b[B" * 3 + b"\r",
                    "dismiss": b"\x1b",
                    "cancel": b"\x03",
                }[action])
                if action in ("approve", "number", "dismiss"):
                    wait_for(b"RECORDED")
                elif action in ("reject", "number-deny"):
                    wait_for(b"denied")
            if action not in ("resume", "interject") and not exiting:
                if mode == "--fullscreen":
                    wait_for(b"Add a")
                    wait_for(b"follow-up")
                else:
                    wait_for(b"ctrl+o transcript" if mode == "--minimal" else b"Ctrl+C exit")
            if mode == "--fullscreen" and action == "text":
                os.write(master, b"/minimal\r")
                wait_for(b"\x1b[?1049l")
                wait_for(b"\x1b[6n")
                os.write(master, b"\x1b[1;1R")
                wait_for(b"ctrl+o transcript")
                os.write(master, b"/fullscreen\r")
                wait_for(b"\x1b[?1049h")
                if CHUNKS[0].encode() not in wait_for(b"Ctrl+x"):
                    raise AssertionError("Switching render modes lost the assistant response")
            if not exiting:
                os.write(master, b"\x03")
                if mode == "--minimal":
                    os.write(master, b"\x03")
            wait_for(b"\x1b[?2004l", timeout=5 if exiting else 20)
            while proc.poll() is None and select.select([master], [], [], 0.1)[0]:
                pending.extend(os.read(master, 65536))
            if proc.wait(timeout=5) != 0 or attrs != termios.tcgetattr(slave):
                raise AssertionError("Unclean terminal exit")
        finally:
            stop_client(proc)
    finally:
        os.close(master)
        os.close(slave)


def check(client, mode, action, observer=None):
    handler = {"text": Model, "native-cr": Model, "native-crlf": Model,
               "queue": SteppedModel, "queue-many": SteppedModel,
               "/quit": InterruptedModel, "/exit": InterruptedModel,
               "queue-now": InterruptedModel, "interject": InterruptedModel}.get(action, Playback)
    with tempfile.TemporaryDirectory(prefix="Aster 终端 ") as tmp, \
            ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
        workspace = Path(tmp).resolve()
        sample = workspace / "sample"
        sample.mkdir()
        server.requests = []
        server.observed = threading.Event()
        server.active = Spec("check", "write", dict(file_path="sample/file.txt", content="test"))
        server.sent, server.outputs, server.available, server.debug = 0, [], False, False
        env = test_environment(workspace, server.server_port)
        env.update(TERM="xterm-256color", LANG="en_US.UTF-8")
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            interact(client, workspace, env, mode, action, server.observed, observer, server.requests)
            if mode == "--fullscreen" and action == "text":
                interact(client, workspace, env, mode, "resume", server.observed, observer)
        finally:
            server.observed.set()
            server.shutdown()
        if action in ("text", "native-cr", "native-crlf"):
            streams = [r for r in server.requests if r.get("stream") is True]
            if len(streams) != 1 or not any(m["role"] == "user" and QUESTION in str(m["content"])
                                            for m in streams[0]["messages"]):
                raise AssertionError("Expected exactly one generation with the pasted prompt")
        elif action in ("/quit", "/exit"):
            turns = [r["messages"][-1] for r in server.requests if r.get("stream") is True]
            if [(m["role"], m["content"]) for m in turns] != [("user", "first")]:
                raise AssertionError("Exiting an active turn submitted a second prompt")
        elif action == "interject":
            calls = [r["messages"] for r in server.requests if r.get("stream") is True]
            users = [[m["content"] for m in turn if m["role"] == "user"] for turn in calls]
            if users != [["first"], ["first", "correction"]]:
                raise AssertionError("The correction must reach the active conversation exactly once")
        elif action == "queue":
            turns = [r["messages"][-1] for r in server.requests if r.get("stream") is True]
            if [(m["role"], m["content"]) for m in turns] != [("user", "first"), ("user", "queued again")]:
                raise AssertionError("Expected exactly the original and edited follow-up requests")
        elif action in ("queue-many", "queue-now"):
            order = ["alpha", "bravo-changed", "charlie"] if action == "queue-many" else ["bravo", "alpha", "charlie"]
            turns = [r["messages"][-1] for r in server.requests if r.get("stream") is True]
            expected = [("user", text) for text in ["first", *order]]
            if [(m["role"], m["content"]) for m in turns] != expected:
                raise AssertionError(f"{action} did not deliver exactly one request per row in the required order")
        elif not server.available or server.sent != (2 if action in ("approve", "number", "dismiss") else 1):
            raise AssertionError(f"Unexpected number of generations after {action}")
        files = {entry.name: entry.read_bytes() for entry in sample.iterdir()}
        if files != ({"file.txt": b"test"} if action in ("approve", "number") else {}):
            raise AssertionError(f"Unexpected workspace effects after {action}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("client", type=Path)
    parser.add_argument("--ktui-screen", action="store_true", help="read synchronized K terminal frames directly")
    args = parser.parse_args()
    binary = args.client.resolve(strict=True)
    for mode in ("--fullscreen", "--no-alt-screen", "--minimal"):
        check(binary, mode, "text")
        print(mode, "text passed", flush=True)
    with tempfile.TemporaryDirectory() as tmp:
        observer = screen_reader(Path(tmp), args.ktui_screen)
        for action in ("native-cr", "native-crlf", "approve", "reject", "number", "number-deny", "dismiss", "cancel",
                       "queue", "queue-many", "queue-now", "interject", "/quit", "/exit"):
            check(binary, "--fullscreen", action, observer)
            print("--fullscreen", action, "passed", flush=True)
