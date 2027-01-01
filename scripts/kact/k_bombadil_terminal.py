"""Exercise the paired K CLI over a PTY with the official Bombadil terminal driver."""
import argparse
from contextlib import contextmanager
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import math
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
TEMPLATE = ROOT / "tests/bombadil/k_terminal.ts"
WELCOME = "Type a message"
READY = "Add a follow-up"
ACTIVE = "Queue a follow-up"
BROWSE = "history   Enter/Tab accept"
ESC, UP, SEND, CANCEL = "\x1b", "\x1b[A", "\x1b[13;5u", "\x03"


def check(ok, message):
    if not ok:
        raise ValueError(message)


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def save(path, data):
    path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def step(name, keys, *present, absent=(), pattern=None, resize=False):
    template = "".join(c if c.isalnum() or c == " " else f"\\x{ord(c):02x}" for c in keys)
    return dict(name=name, keys=pattern or template, all=present, none=absent, resize=resize)


def done(answer):
    return step("exit after completion", "/exit\r", answer, READY)


def scenarios():
    start = step("start held turn", "HoldProbe\r", WELCOME)
    queue = step("queue first", "draft\r", "LiveChunk", ACTIVE)
    select = step("select", UP, "1 queued", "#1 draft")
    edit = step("edit", "e", "e:edit", "› #1 draft")
    plans = {
        "read-history": [
            step("draft", "ReadProx", WELCOME),
            step("repair and send", "\x7fbe\r", "ReadProx"),
            step("browse", UP, "SignalReady42", READY),
            step("accept without sending", "\t", BROWSE, "ReadProbe"),
            step("discard draft", CANCEL, "ReadProbe", absent=(BROWSE, READY)),
            step("follow up", "RecallProbe\r", "SignalReady42", READY),
            step("session info", "/session-info\r", "RecallReady42", READY),
            step("close info", ESC, "Session ID:", "Working directory:", "local/fixture"),
            done("RecallReady42")],
        "editor": [
            step("seed draft", "Azt", WELCOME),
            step("left and backspace", "\x1b[D\x7fs", "Azt"),
            step("end", "\x1b[Fer", "Ast"),
            step("home", "\x1b[HK", "Aster", absent=("Type a message",)),
            step("delete before cursor", "\x1b[3~", "KAster"),
            step("clear", CANCEL, "Kster"),
            step("bracketed paste", "\x1b[200~银河麒麟\n第二行\x1b[201~", WELCOME),
            step("submit once", "\r", "第二行"),
            done("UnicodeOK")],
        "resize": [
            step("random size", "", WELCOME, resize=True),
            step("random prompt", "", WELCOME, pattern=r"Fuzz[A-H][0-9]{3}\r"),
            step("resize transcript", "", "EchoOK", READY, resize=True),
            done("EchoOK")],
        "queue-edit": [
            start, queue, select, edit,
            step("save", "-fix\r", "Editing queued #1"),
            step("review", UP, "#1 draft-fix", "1 queued"),
            step("return", ESC, "e:edit", "draft-fix"),
            done("EditedOK")],
        "queue-order": [
            start, queue,
            step("second", "move\r", "1 queued"),
            step("open queue", "/queue\r", "2 queued", "#2 move"),
            step("close queue", ESC, "Queued prompts", "1. draft", "2. move", "Esc close"),
            step("pick second", UP, "2 queued", "#2 move", absent=("Queued prompts",)),
            step("reorder", "K", "› #2 move"),
            step("next", "j", "› #1 move", "#2 draft"),
            step("delete", "x", "› #2 draft"),
            done("ReorderOK")],
        "interject": [start, step("send now", "correct"+SEND, "LiveChunk", ACTIVE), done("InterjectOK")],
        "queue-send": [start, queue, step("send queued now", SEND, "1 queued"), done("SendNowOK")],
        "cancel-retry": [start, queue, step("cancel held turn", CANCEL, "1 queued"),
                         step("restore paused draft", UP, "Queue paused"),
                         step("retry explicitly", "\r", "draft", absent=("Queue paused", ACTIVE)),
                         done("RetryOK")],
        "permission-allow": [step("request write", "PermitProbe\r", WELCOME),
                             step("choose once", "\x1b[B", "Permission requested:", "Enter confirm"),
                             step("approve", "\r", "Permission requested:", "› 1. Yes, proceed"), done("WriteOK")],
        "permission-deny": [step("request write", "DenyProbe\r", WELCOME),
                            step("dismiss", ESC, "Permission requested:", "Esc dismiss"), done("DeniedOK")],
    }
    down = "\x1b[B"
    plans.update({
        "permission-reject": [
            step("request write", "DenyProbe\r", WELCOME),
            step("enter with no choice", "\r", "Permission requested:", "Enter confirm", absent=("› ",)),
            step("select rejection", down*3, "Permission requested:", "Enter confirm", absent=("› ",)),
            step("decline explicitly", "\r", "› 3. No"),
            step("new turn after rejection", "StillHere\r", "[failed]", "denied", READY),
            done("StillOK")],
        "permission-session": [
            step("request write", "PermitProbe\r", WELCOME),
            step("select session permission", down*2, "Permission requested:", "Enter confirm"),
            step("approve for session", "\r", "› 2. Yes, and always allow"),
            step("request another write", "AgainProbe\r", "WriteOK", READY),
            done("AgainOK")],
        "permission-digit-allow": [
            step("request write", "PermitProbe\r", WELCOME),
            step("allow once", "1", "Permission requested:", "1. Yes, proceed", "1/3:select"), done("WriteOK")],
        "permission-digit-session": [
            step("request write", "PermitProbe\r", WELCOME),
            step("allow session", "2", "Permission requested:", "2. Yes, and always allow"),
            step("second write", "AgainProbe\r", "WriteOK", READY), done("AgainOK")],
        "permission-digit-reject": [
            step("request write", "DenyProbe\r", WELCOME),
            step("ignore out of range", "9", "Permission requested:", "3. No"),
            step("ignore bracketed paste", "\x1b[200~1\x1b[201~", "Permission requested:", absent=("› ",)),
            step("ignore burst", "12", "Permission requested:", absent=("› ",)),
            step("no shortcuts on approval", "\x18", "Permission requested:", absent=("› ",)),
            step("reject", "3", "Permission requested:", "3. No", absent=("› ", "Keyboard shortcuts")),
            step("follow up", "StillHere\r", "[failed]", "denied", READY), done("StillOK")],
        "permission-navigation": [
            step("request write", "DenyProbe\r", WELCOME),
            step("first", "j", "Permission requested:", "Tab:next option"),
            step("second", "j", "› 1. Yes, proceed"),
            step("previous", "k", "› 2. Yes, and always allow"),
            step("advance", "\t\t", "› 1. Yes, proceed"),
            step("wrap", "\t", "› 3. No"),
            step("reject", "3", "› 1. Yes, proceed"),
            step("follow up", "StillHere\r", "[failed]", "denied", READY), done("StillOK")],
        "editor-kill-yank": [
            step("seed draft", "StillHere", WELCOME),
            step("cut suffix", "\x01" + "\x06"*5 + "\x0b", "StillHere"),
            step("restore suffix", "\x19", "Still", absent=("StillHere",)),
            step("cut prefix", "\x15", "StillHere"),
            step("restore prefix", "\x19", WELCOME),
            step("submit", "\r", "StillHere"), done("StillOK")],
        "help": [
            step("open help", "/help\r", WELCOME, "/new", "/minimal"),
            step("browse keys", "\t", "Commands", "/session-info", "/goal status", "/tools", "/mcp",
                 "Tab shortcuts", absent=("/compact-mode",)),
            step("close", ESC, "Keyboard shortcuts", "Ctrl+y", "Tab commands"),
            step("type draft", "StillHere", WELCOME),
            step("open commands", "\x10", "StillHere", "Ctrl+p:commands"),
            step("preserve draft", "\x1b[200~ignore\x1b[201~", "Commands", "Tab shortcuts"),
            step("ignore submit", "\r", "Commands", "Tab shortcuts"),
            step("dismiss", ESC, "Commands", "Tab shortcuts"),
            step("open keyboard help", "\x18", "StillHere", "Ctrl+x:shortcuts", absent=("ignore",)),
            step("resize help", "", "Keyboard shortcuts", "Ctrl+Enter", resize=True),
            step("close after resize", CANCEL, "Keyboard shortcuts", "Ctrl+y"),
            step("submit unchanged", "\r", "StillHere", absent=("ignore",)), done("StillOK")],
        "scroll": [
            step("request long answer", "LongProbe\r", WELCOME),
            step("page up", "\x1b[5~", "Line060", READY),
            step("back down", "\x1b[6~", "Line045", absent=("Line060",)),
            done("Line060")],
        "queue-escape": [start, queue, select, edit,
                         step("revise", "oops", "Editing queued #1"),
                         step("revert", ESC, "draftoops"),
                         step("send original only", SEND, "#1 draft", absent=("oops",)),
                         done("SendNowOK")],
        "queue-batch": [
            start, queue, step("append", "move\r", "1 queued"),
            step("select last", UP, "2 queued", "#2 move"),
            step("select first", "k", "› #2 move"),
            step("demote", "J", "› #1 draft"),
            step("release selection", ESC, "› #2 draft", "#1 move"),
            done("SendNowOK")],
        "suggestion": [
            step("ask", "StillHere\r", WELCOME),
            step("accept with Tab", "\t", "StillOK", "Next question?"),
            step("submit prediction", "\r", "Next question?", absent=(READY,)),
            step("dismiss new prediction", ESC, "AcceptedOK", "Other question?"),
            done("AcceptedOK")],
        "history-revert": [
            step("send first", "StillHere\r", WELCOME),
            step("send second", "move\r", "StillOK", READY),
            step("latest", UP, "ReorderOK", READY),
            step("older", UP, BROWSE, "move"),
            step("escape", ESC, BROWSE, "StillHere"),
            done("ReorderOK")],
    })
    return plans


class Provider(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def event(self, delta, end=None):
        raw = json.dumps({"choices": [dict(delta=delta, index=0, finish_reason=end)]}, ensure_ascii=False)
        suffix = "data: [DONE]\n\n" if end else ""
        self.wfile.write(("data: " + raw + "\n\n" + suffix).encode())
        self.wfile.flush()

    def call(self, name, **params):
        content = dict(name=name, arguments=json.dumps(params))
        self.event(dict(role="assistant", tool_calls=[dict(index=0, id="probe1", type="function", function=content)]))

    def do_POST(self):
        s = self.server
        channel = "headers"
        try:
            size = int(self.headers["Content-Length"])
            check(self.path == "/v1/chat/completions" and 0 < size < 4194304, "bad route")
            data = json.loads(self.rfile.read(size))
            check(data["model"] == "fixture", "unexpected model")
            channel = "stream" if data.get("stream") else "auxiliary"
            if not data.get("stream"):
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                content = "{}"
                if s.case == "suggestion" and "Suggest optional follow-up questions" in str(data["messages"]):
                    question = "Next question?" if len(s.requests) == 1 else "Other question?"
                    content = json.dumps(dict(primary=question, alternatives=[]))
                message = dict(role="assistant", content=content)
                self.wfile.write(json.dumps(dict(choices=[dict(message=message, finish_reason="stop")])).encode())
                return
            messages = data["messages"]
            users = [m["content"] for m in messages if m["role"] == "user"]
            check(users and data.get("tools"), "missing user or tool schema")
            assistant = [m.get("content") for m in messages if m["role"] == "assistant"]
            last, prompt = messages[-1], users[-1]
            s.requests.append(dict(users=users, assistant=assistant, role=last["role"], elapsed=time.monotonic()-s.start))
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            end = "stop"
            if len(users) == 2 and users[0] == "BlockedProbe":
                check(prompt.startswith("[host tool recovery] The action was refused before execution."),
                      "missing host refusal")
                check(messages[-2]["role"] == "tool" and "Tool denied by the active policy" in str(messages[-2]["content"]),
                      "missing policy receipt")
                calls = messages[-3]["tool_calls"]
                check(len(calls) == 1 and calls[0]["function"]["name"] == "write" and
                      calls[0]["id"] == messages[-2]["tool_call_id"] and calls[0]["id"], "wrong refused call")
                check(not (s.work / "report.txt").exists(), "blocked write committed")
                self.event(dict(content="BlockedOK"))
            elif last["role"] == "tool":
                # ACP normalizes provider call IDs. Match the receipt to the
                # actual preceding function and identity in the model history.
                name = "read" if prompt == "ReadProbe" else "write"
                calls = messages[-2].get("tool_calls", [])
                check(len(calls) == 1 and calls[0]["function"]["name"] == name and
                      last["tool_call_id"] == calls[0]["id"] and last["tool_call_id"], "tool call identity")
                if prompt == "ReadProbe":
                    check("FIREFLY42" in str(last["content"]), "read missing file content")
                    answer = "SignalReady42"
                elif prompt == "PermitProbe":
                    check((s.work / "report.txt").read_text() == "verified", "write not committed")
                    answer = "WriteOK"
                elif prompt == "AgainProbe":
                    check((s.work / "second.txt").read_text() == "verified", "second write not committed")
                    answer = "AgainOK"
                elif prompt == "DenyProbe":
                    check(not (s.work / "report.txt").exists(), "dismissal wrote a file")
                    answer = "DeniedOK"
                else:
                    raise ValueError("unexpected receipt")
                self.event(dict(content=answer))
            elif prompt in ("ReadProbe", "PermitProbe", "DenyProbe", "AgainProbe", "BlockedProbe"):
                if prompt == "ReadProbe":
                    self.call("read", file_path="probe.txt")
                else:
                    self.call("write", file_path="second.txt" if prompt == "AgainProbe" else "report.txt", content="verified")
                end = "tool_calls"
            elif prompt == "HoldProbe":
                self.event(dict(content="LiveChunk"))
                s.closed.wait(s.hold)
                if s.closed.is_set():
                    return
                s.released = time.monotonic()-s.start
                self.event(dict(content="TailDone"))
            elif prompt == "LongProbe":
                self.event(dict(content="\n".join(f"Line{i:03}" for i in range(1,61))))
            elif prompt == "RecallProbe":
                check("SignalReady42" in assistant, "assistant context lost")
                self.event(dict(content="RecallReady42"))
            elif re.fullmatch(r"Fuzz[A-H][0-9]{3}", prompt):
                self.event(dict(content="EchoOK " + prompt))
            else:
                answer = {"Next question?": "AcceptedOK", "StillHere": "StillOK", "银河麒麟\n第二行": "UnicodeOK", "move": "ReorderOK", "draft-fix": "EditedOK",
                          "correct": "InterjectOK", "draft": "RetryOK" if s.case == "cancel-retry" else "SendNowOK"}
                self.event(dict(content=answer[prompt]))
            self.event({}, end)
        except (BrokenPipeError, ConnectionResetError):
            if s.case not in ("interject", "queue-send", "cancel-retry", "queue-escape"):
                s.errors.append("unexpected disconnect " + channel)
        except Exception as exc:
            s.errors.append(str(exc)[:160])


@contextmanager
def profile(pair, case, hold):
    with tempfile.TemporaryDirectory(prefix="k-bombadil-") as tmp, \
            ThreadingHTTPServer(("127.0.0.1", 0), Provider) as server:
        root = Path(tmp).resolve()
        work, home = root / "sample space", root / "home"
        work.mkdir()
        home.mkdir()
        config = home / "fixture.acl"
        config.write_text('default_model="local/fixture"\nimport_accounts = []\nproject_doc_max_bytes = 0\n'
                          'memory { llm_extraction = false }\nproviders "local" { api_key="synthetic" '
                          'base_url="http://127.0.0.1:%d/v1" models "fixture" {} }\n' % server.server_port)
        (work / "probe.txt").write_text("FIREFLY42")
        env = dict(PATH=os.pathsep.join([str(pair), "/usr/bin", "/bin"]), HOME=str(home),
                   ASTER_HOME=str(home / ".aster"), ASTER_CONFIG=str(config), ASTER_STATE_HOME=str(home / "state"),
                   TMPDIR=str(root), GIT_CEILING_DIRECTORIES=str(root), TERM="xterm-256color",
                   LANG="C.UTF-8" if sys.platform.startswith("linux") else "en_US.UTF-8",
                   ASTER_DISABLE_GROK_ACCOUNT="1", ASTER_DISABLE_CURSOR_ACCOUNT="1",
                   ASTER_DISABLE_CODEX_ACCOUNT="1", ASTER_DISABLE_QUARK_ACCOUNT="1")
        server.requests, server.errors = [], []
        server.closed = threading.Event()
        server.case, server.start, server.hold, server.released, server.work = case, time.monotonic(), hold, None, work
        thread = threading.Thread(target=server.serve_forever, args=(.025,), daemon=True)
        thread.start()
        try:
            yield server, env
        finally:
            server.closed.set()
            server.shutdown()
            thread.join()


def paired(pid, agent):
    # Only inspect the test's own descendants, not process arguments.
    tree = [pid]
    if sys.platform == "darwin":
        # A system-wide ps snapshot can miss short-lived editor sessions.
        import ctypes
        lib = ctypes.CDLL("/usr/lib/libproc.dylib")
        path = ctypes.create_string_buffer(4096)
        for parent in tree:
            children = (ctypes.c_int * 64)()
            lib.proc_listchildpids(parent, children, ctypes.sizeof(children))
            for child in children:
                if child > 0 and child not in tree:
                    tree.append(child)
                    if lib.proc_pidpath(child, path, len(path)) > 0 and os.path.samefile(path.value, agent):
                        return True
        return False
    for parent in tree:
        for listing in (Path("/proc") / str(parent) / "task").glob("*/children"):
            try:
                for child in listing.read_text().split():
                    image = Path("/proc") / child / "exe"
                    if image.samefile(agent):
                        return True
                    tree.append(int(child))
            except (ProcessLookupError, FileNotFoundError):
                continue
    return False


def run(binary, pair, plan, case, target, limit, hold):
    target.mkdir()
    spec = target / "terminal.ts"
    spec.write_text(TEMPLATE.read_text().replace("/*SCENARIO*/[]", json.dumps(plan, ensure_ascii=False)))
    trace = target / "trace.bin"
    with profile(pair, case, hold) as (server, env):
        cmd = [binary, "terminal", "test", "--time-limit", f"{limit}s", "--exit-on-violation",
               "--columns", "129", "--rows", "37", "--quiescence-timeout-ms", "20",
               "--output-path", trace, "--specification", spec,
               "--", pair / "aster", "--permission-mode", "default", "--fullscreen", "--model", "local/fixture"]
        proc = subprocess.Popen(cmd, env=env, cwd=server.work, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL, start_new_session=True)
        found = False
        try:
            while proc.poll() is None and not found and time.monotonic() - server.start < limit:
                found = paired(proc.pid, pair / "aster-acp")
                if not found:
                    time.sleep(.04)
            proc.wait(timeout=limit+15)
        finally:
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait()
        changed = server.work / "report.txt"
        extra = server.work / "second.txt"
        record = dict(second=extra.read_text() if extra.exists() else None, exit=proc.returncode, agent=found, requests=server.requests, errors=server.errors,
                      release=server.released, write=changed.read_text() if changed.exists() else None,
                      fixture=(server.work / "probe.txt").read_text(),
                      files=sorted(f.name for f in server.work.iterdir() if f.name != ".aster"),
                      spec=sha(spec), trace=sha(trace))
        save(target / "run.json", record)


def effect(case, record, sent):
    calls = record["requests"]
    check(not record["errors"], str(record["errors"]))
    check(record["agent"] and record["exit"] == 0, "missing ACP child or driver failed")
    allow = case in ("permission-allow", "permission-session", "permission-digit-allow", "permission-digit-session")
    twice = case in ("permission-session", "permission-digit-session")
    files = ["probe.txt"] + ["report.txt"] * allow + ["second.txt"] * twice
    check(record["write"] == ("verified" if allow else None), "incorrect file effect")
    check(record["second"] == ("verified" if twice else None), "incorrect second write")
    check(record["fixture"] == "FIREFLY42" and record["files"] == files, "unexpected workspace mutation")
    if case in ("editor-kill-yank", "help"):
        expected = [["StillHere"]]
    elif case == "suggestion":
        expected = [["StillHere"], ["StillHere", "Next question?"]]
    elif case == "scroll":
        expected = [["LongProbe"]]
    elif case == "history-revert":
        expected = [["StillHere"], ["StillHere", "move"]]
    elif case == "queue-batch":
        expected = [["HoldProbe"], ["HoldProbe", "move"], ["HoldProbe", "move", "draft"]]
        check(record["release"] is not None and calls[1]["elapsed"] >= record["release"] and
              "LiveChunkTailDone" in calls[1]["assistant"] and "ReorderOK" in calls[2]["assistant"], "wrong order")
    elif case == "resize":
        expected = [[sent[0].rstrip("\r")]]
    elif case == "editor":
        expected = [["银河麒麟\n第二行"]]
    elif case == "read-history":
        expected = [["ReadProbe"], ["ReadProbe"], ["ReadProbe", "RecallProbe"]]
        check(calls[1]["role"] == "tool" and "SignalReady42" in calls[2]["assistant"], "missing tool or context")
    elif case in ("permission-reject", "permission-digit-reject", "permission-navigation"):
        expected = [["DenyProbe"], ["DenyProbe", "StillHere"]]
        check(calls[1]["role"] == "user" and "denied" in calls[1]["assistant"],
              "explicit rejection must stop the current turn")
    elif case.startswith("permission-"):
        expected = [["PermitProbe" if allow else "DenyProbe"]] * 2
        if twice:
            expected += [["PermitProbe", "AgainProbe"]] * 2
            check(calls[3]["role"] == "tool", "second receipt missing")
        check(calls[1]["role"] == "tool", "missing permission outcome")
    else:
        follow = {"queue-edit": "draft-fix", "queue-order": "move", "interject": "correct",
                  "queue-send": "draft", "cancel-retry": "draft", "queue-escape": "draft"}[case]
        expected = [["HoldProbe"], ["HoldProbe", follow]]
        if case in ("queue-edit", "queue-order"):
            check(record["release"] is not None and calls[1]["elapsed"] >= record["release"]
                  and "LiveChunkTailDone" in calls[1]["assistant"], "queue advanced early or lost previous answer")
        else:
            check(record["release"] is None or calls[1]["elapsed"] < record["release"], "late intervention")
    check([c["users"] for c in calls] == expected, "turn sequence changed")
    previous = -1
    for i, call in enumerate(calls):
        check(math.isfinite(call["elapsed"]) and 0 <= call["elapsed"] and call["elapsed"] > previous,
              "invalid request time")
        previous = call["elapsed"]
        role = "tool" if i > 0 and expected[i] == expected[i-1] else "user"
        check(call["role"] == role, "unexpected request role")


def audit(binary, plan, case, target):
    trace = target / "trace.bin"
    record = json.loads((target / "run.json").read_text())
    spec = target / "terminal.ts"
    check(record["spec"] == sha(spec) and record["trace"] == sha(trace), "input digest changed")
    check(spec.read_text() == TEMPLATE.read_text().replace("/*SCENARIO*/[]", json.dumps(plan, ensure_ascii=False)),
          "specification changed")
    steps, sent = [], []
    prev = None
    count = 0
    with tempfile.TemporaryFile() as errors, subprocess.Popen([binary, "trace", "--json", trace],
            env=dict(os.environ, RUST_LOG="warn"), stdout=subprocess.PIPE, stderr=errors) as reader:
        try:
            for line in reader.stdout:
                row = json.loads(line)
                check("metadata" in row and row["index"] == count, "trace error or non-contiguous state")
                count += 1
                m = row["metadata"]
                view = next(s["value"] for s in m["snapshots"] if s["name"] == "ui")
                check(not m["violations"] and view["cursorOK"] and not view["failed"], "terminal property violation")
                action = m["action"]
                if action not in (None, "Wait", {"Wait": {}}):
                    check(prev and len(steps) < len(plan), "unexpected input")
                    step = plan[len(steps)]
                    check(all(s in prev["text"] for s in step["all"]) and
                          not any(s in prev["text"] for s in step["none"]), "wrong screen before "+step["name"])
                    if step["resize"]:
                        size = action["Resize"]["size"]
                        check(28 <= size["rows"] <= 44 and 93 <= size["columns"] <= 145 and
                              size["rows"] == view["rows"] and size["columns"] == view["columns"], "resize mismatch")
                    else:
                        keys = action["TypeText"]["text"]
                        check(re.fullmatch(step["keys"], keys), "key mismatch")
                        sent.append(keys)
                    steps.append(step["name"])
                prev = view
        finally:
            reader.stdout.close()
            reader.wait(timeout=20)
        check(not reader.returncode and not errors.tell(), "trace invalid")
    check(steps == [s["name"] for s in plan], f"missing steps after {steps[-1:]}")
    check(prev and prev["exit"] == {"code": 0, "signal": None}, "no clean terminal exit")
    effect(case, record, sent)
    return dict(case=case, trace=record["trace"], receipt=sha(target / "run.json"),
                states=count, steps=steps, requests=len(record["requests"]))


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--pair", type=Path, required=True)
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--rounds", type=int, default=3)
    p.add_argument("--seconds", type=int, default=25)
    p.add_argument("--hold", type=float, default=4)
    p.add_argument("--case", action="append", choices=scenarios())
    p.add_argument("--audit", action="store_true")
    p.add_argument("--binary", type=Path)
    args = p.parse_args()
    pair, out = args.pair.resolve(), args.out.resolve()
    if args.binary:
        binary = args.binary.resolve(strict=True)
        pins = dict((name, digest) for digest, name in (line.split() for line in
                    (ROOT/".kact/bombadil-v0.9.0.sha256").read_text().splitlines()))
        check(sha(binary) == pins[binary.name], "Bombadil digest")
    else:
        from bombadil import install
        binary = install()
    check(subprocess.check_output([binary,"--version"]).strip() == b"bombadil 0.9.0", "version")
    plan = scenarios()
    cases = args.case or list(plan)
    check(len(set(cases)) == len(cases) and args.rounds > 0, "empty or repeated test")
    meta = json.loads((pair.parent / "pair.json").read_text())
    check(meta["schema"] == "aster.k.tui-pair.v1", "pure K pair required")
    hashes = {n:sha(pair / n) for n in ("aster","aster-acp")}
    check(hashes == meta["binaries"], "binary mismatch")
    info = dict(build_id=meta["build_id"], binaries=hashes, driver=sha(binary), template=sha(TEMPLATE),
                runner=sha(Path(__file__)), rounds=args.rounds, cases=cases)
    if not args.audit:
        out.mkdir(parents=True)
    results, failed = [], []
    for n in range(args.rounds):
        for name in cases:
            target = out / f"{name}-{n+1}"
            try:
                if not args.audit:
                    run(binary, pair, plan[name], name, target, args.seconds, args.hold)
                results.append(audit(binary, plan[name], name, target))
                print("PASS", target.name, flush=True)
            except Exception as e:
                failed.append(dict(case=target.name, error=str(e)))
                print("FAIL", target.name, str(e)[:150], flush=True)
    check(hashes == {n:sha(pair / n) for n in hashes}, "candidate changed")
    report = dict(**info, results=results, failures=failed)
    if args.audit:
        check(report == json.loads((out / "report.json").read_text()), "audit mismatch")
    else:
        save(out / "report.json", report)
    check(not failed and len(results) == len(cases)*args.rounds, "terminal runs incomplete")


if __name__ == "__main__":
    main()
