#!/usr/bin/env python3
"""Exercise a paired K CLI and K ACP on a real PTY using a loopback-only model."""
import argparse
import ctypes
import fcntl
import hashlib
import json
import os
from pathlib import Path
import select
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

QUESTIONS = ["请用中文回答，麒麟编号是多少？", "继续用中文复述刚才的编号。"]
ANSWERS = ["银河编号七三二", "前文编号七三二"]


def check(ok, reason):
    if not ok:
        raise RuntimeError(reason)


def paired_child(parent, acp):
    # Inspect only the direct children of our own TUI. Never read argv or the environment.
    if sys.platform.startswith("linux"):
        for listing in Path("/proc/{}/task".format(parent)).glob("*/children"):
            for child in listing.read_text().split():
                image = Path("/proc") / child / "exe"
                if image.exists() and image.samefile(acp):
                    return True
    elif sys.platform == "darwin":
        lib = ctypes.CDLL("/usr/lib/libproc.dylib")
        pids = (ctypes.c_int * 64)()
        lib.proc_listchildpids(parent, pids, ctypes.sizeof(pids))
        for child in pids:
            if child > 0:
                path = ctypes.create_string_buffer(4096)
                if lib.proc_pidpath(child, path, len(path)) > 0 and os.path.samefile(path.value, acp):
                    return True
    return False


class Model(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        try:
            n = int(self.headers.get("Content-Length", "-1"))
            check(self.path == "/v1/chat/completions" and 0 < n < 4 * 1024 * 1024, "model route")
            request = json.loads(self.rfile.read(n))
            streaming = request.get("stream") is True
            if streaming:
                server = self.server
                check(request["model"] == "gpt", "unexpected model")
                step = server.count
                check(step < len(QUESTIONS), "duplicate generation")
                check(paired_child(server.pid, server.acp), "paired ACP was not the CLI child")
                messages = request["messages"]
                users = [m["content"] for m in messages if m["role"] == "user"]
                check(users == QUESTIONS[:step + 1], "Chinese prompts or order changed")
                if step:
                    replies = [m["content"] for m in messages if m["role"] == "assistant"]
                    check(replies == ANSWERS[:step], "assistant context missing")
                frames = [{"delta": {"content": ANSWERS[step]}}, {"delta": {}, "finish_reason": "stop"}]
                body = "".join("data: " + json.dumps({"choices": [part]}, ensure_ascii=False)
                               + "\n\n" for part in frames) + "data: [DONE]\n\n"
                server.count += 1
            else:
                body = json.dumps({"choices": [{"index": 0, "finish_reason": "stop",
                                   "message": {"role": "assistant", "content": "[]"}}]})
            payload = body.encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream" if streaming else "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
        except Exception as exc:
            self.server.failure = str(exc) if isinstance(exc, RuntimeError) else type(exc).__name__
            self.send_error(400)


def interact(cli, server, env, work, timeout):
    master, slave = os.openpty()
    child = None
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 28, 100, 0, 0))
        saved = termios.tcgetattr(slave)
        child = subprocess.Popen([str(cli), "--fullscreen"], stdin=slave, stdout=slave,
                                 stderr=slave, cwd=work, env=env, start_new_session=True)
        server.pid = child.pid
        pending = bytearray()

        def wait(marker, stage):
            deadline = time.monotonic() + timeout
            while marker not in pending:
                check(not server.failure, server.failure)
                check(time.monotonic() < deadline and len(pending) < 8388608, "timeout at " + stage)
                if select.select([master], [], [], .1)[0]:
                    pending.extend(os.read(master, 65536))
                else:
                    check(child.poll() is None, "early exit at " + stage)
            del pending[:pending.index(marker) + len(marker)]

        wait(b"\x1b[?1049h", "fullscreen")
        wait(b"mock/gpt", "model startup")
        check(not termios.tcgetattr(slave)[3] & (termios.ICANON | termios.ECHO), "raw mode missing")
        for step, question in enumerate(QUESTIONS):
            os.write(master, b"\x1b[200~" + question.encode() + b"\x1b[201~\r")
            wait(ANSWERS[step].encode(), "Chinese answer " + str(step + 1))
            wait(b"Add a", "input readiness")
            wait(b"follow-up", "follow-up")
        os.write(master, b"/exit\r")
        wait(b"\x1b[?1049l", "leave fullscreen")
        check(child.wait(timeout=timeout) == 0, "nonzero exit")
        check(termios.tcgetattr(slave) == saved, "terminal settings not restored")
    finally:
        if child is not None and child.poll() is None:
            os.killpg(child.pid, signal.SIGTERM)
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(child.pid, signal.SIGKILL)
                child.wait()
        os.close(master)
        os.close(slave)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("aster", type=Path)
    parser.add_argument("--timeout", type=int, default=120, help="seconds per terminal milestone")
    args = parser.parse_args()
    cli = args.aster.resolve(strict=True)
    acp = cli.with_name("aster-acp").resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="k-pty-") as tmp, ThreadingHTTPServer(("127.0.0.1", 0), Model) as server:
        home = Path(tmp).resolve()
        work = home / "麒麟 项目"
        work.mkdir()
        profile = home / ".aster"
        profile.mkdir()
        config = profile / "config.acl"
        config.write_text('''default_model = "mock/gpt"
import_accounts = []
project_doc_max_bytes = 0
memory { llm_extraction = false }
providers "mock" {
  protocol = "openai"
  base_url = "http://127.0.0.1:%d/v1"
  api_key = "synthetic"
  models "gpt" {}
}
''' % server.server_port, encoding="utf-8")
        env = dict(HOME=str(home), TMPDIR=str(home), LANG="C.UTF-8", TERM="xterm-256color",
                   PATH=str(cli.parent) + ":/usr/bin:/bin", GIT_CEILING_DIRECTORIES=str(home),
                   ASTER_CONFIG=str(config), ASTER_HOME=str(profile), ASTER_STATE_HOME=str(home / "state"),
                   ASTER_DISABLE_GROK_ACCOUNT="1", ASTER_DISABLE_CURSOR_ACCOUNT="1",
                   ASTER_DISABLE_CODEX_ACCOUNT="1", ASTER_DISABLE_QUARK_ACCOUNT="1")
        builds = [subprocess.check_output([str(p), "--build-id"], cwd=work, env=env, timeout=args.timeout,
                                         stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL).strip()
                  for p in (cli, acp)]
        check(builds[0].startswith(b"aster-cli-pair-v1:") and builds[0] == builds[1], "pair build ID mismatch")
        server.acp = acp
        server.count = 0
        server.failure = ""
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            interact(cli, server, env, work, args.timeout)
            check(not server.failure, server.failure)
            check(server.count == 2, "expected two model generations")
        finally:
            server.shutdown()
            worker.join()
    return dict(status="PASS", python=sys.version.split()[0], buildId=builds[0].decode(),
                sha256={p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in (cli, acp)},
                pty="100x28", pairedChild=True, chineseInputs=2, chineseAnswers=2,
                model="loopback", contextVerified=True, exitCommand="/exit", exitCode=0, restored=True)


if __name__ == "__main__":
    try:
        print(json.dumps(main()))
    except Exception as error:
        print(json.dumps(dict(status="FAIL", error=str(error) if isinstance(error, RuntimeError)
                              else type(error).__name__)), file=sys.stderr)
        sys.exit(1)
