"""Exercise recovery paths of a native K pair using Bombadil external actions.

Use --pair <candidate/bin> --out <new directory>. Repeat with --audit to
independently decode the three saved traces without relaunching the pair.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stdout
import ctypes
import fcntl
import hashlib
from http.server import ThreadingHTTPServer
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

import interrupted_followup
import k_bombadil_cli as base
import session_contracts
from k_bombadil_cli import ROOT, RUNS, cli, engine, require, sha

DRIVER = Path(__file__).resolve()
SPEC = ROOT / "tests/bombadil/k_recovery.ts"
PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
IMAGE = dict(type="image", mimeType="image/png", data=PNG)
INVALID = {
    "malformed": ("{", "Invalid JSON"),
    "wrapper": ('{"type":"other"}', "Expected an ACP wrapper"),
    "missing": ('{"type":"acp"}', "Missing content"),
    "scalar": ('{"type":"acp","content":42}', "Expected an array of ACP content blocks"),
    "unknown": ('[{"type":"audio"}]', "Unsupported ACP content block (expected text or image)"),
    "wrong-text": ('[{"type":"text","text":false}]', "Invalid ACP text"),
    "whitespace": ('[{"type":"text","text":"   "}]', "prompt is empty"),
    "mime": (json.dumps([dict(IMAGE, mimeType="image/tiff")]), "Unsupported ACP image format"),
    "base64": (json.dumps([dict(IMAGE, data="!bad")]), "Invalid ACP image data"),
    "empty-image": (json.dumps([dict(IMAGE, data="")]), "Invalid ACP image data"),
    "utf8-file": (b"\xff", "Invalid UTF-8"),
    "missing-file": (None, "Failed to read prompt file"),
}
GROUPS = {"titles": ("collision",), "resume": ("consecutive", "cycle", "cancel", "image"),
          "image": ("inline", "file"), "invalid": tuple(INVALID), "terminal": ("acp-loss",)}
ACTIONS = [f"{group}:{case}" for group, cases in GROUPS.items() for case in cases]


def manifest(pair):
    data = base.manifest(pair)
    data.update(schema="aster.k.bombadil-recovery.v1", actions=ACTIONS)
    for path in [DRIVER, SPEC, Path(interrupted_followup.__file__), Path(session_contracts.__file__)]:
        data["sources"][path.relative_to(ROOT).as_posix()] = sha(path)
    return data


def send(invoke, work, *args, diagnostic=""):
    raw = invoke(*args, "--output-format", "json", diagnostic=diagnostic)
    cli.project("json", raw.encode(), work)
    return json.loads(raw)["sessionId"]


def streams(model):
    return [r["messages"] for r in model.requests if r.get("stream") is True]


def titles(client):
    with base.fixture(client) as (root, work, env, model, invoke):
        questions = ("甲的原文", "乙的原文")
        first, second = [send(invoke, work, "-p", q) for q in questions]
        sessions = root / ".aster/sessions"
        paths = {p.parent.name: p for p in sessions.glob("*/*/summary.json")}
        require(set(paths) == {first, second} and first != second, "expected two sessions")
        target = " 标题 example "
        reasons = []
        for manual in ((), (first, second), (first,)):
            # Seed only the title metadata of these two real headless sessions.
            for sid, path in paths.items():
                obj = json.loads(path.read_bytes())
                obj.update(generated_title="标题 Example", title_is_manual=sid in manual)
                path.write_text(json.dumps(obj), encoding="utf-8")
            if len(manual) == 1:
                break
            before = base.doctor.snapshot(sessions)
            count = len(model.requests)
            row = base.tui_sessions.invoke(client, ["--resume", target, "-p", "不能发送"], work, env)
            lines = row["stderr"].splitlines()
            require(row["status"] == 1 and not row["stdout"] and len(lines) == 4 and
                    lines[0] == 'Error: Multiple sessions match title "标题 example":' and
                    set(lines[1:3]) == {f'  {sid}  "标题 Example"' for sid in paths} and
                    lines[-1] == "Resume by session id instead: aster --resume <session-id>",
                    "ambiguous resume must identify both sessions and recommend UUID")
            require(len(model.requests) == count and before == base.doctor.snapshot(sessions),
                    "ambiguous selection reached model or changed history")
            reasons.append(cli.digest(row))

        histories = []
        for i, sid in enumerate((first, second)):
            diagnostic = "" if i else f"Resuming session {sid} (matched by title)\n"
            selected = send(invoke, work, "--resume", sid if i else target, "-p", "继续", diagnostic=diagnostic)
            turns = streams(model)
            require(selected == sid and len(turns) == 3 + i and turns[-1][1:] == [
                dict(role="user", content=questions[i]), dict(role="assistant", content=cli.ANSWER),
                dict(role="user", content="继续")], "wrong session or foreign history")
            histories.append(cli.digest(turns[-1][1:]))
        return dict(ambiguous=reasons, manual_then_uuid=histories, streams=len(turns))


def prompt(client, group, case):
    with base.fixture(client) as (root, work, env, model, invoke):
        if group == "invalid":
            data, reason = INVALID[case]
            args, source = ["--prompt-json", data], "--prompt-json"
            if not isinstance(data, str):
                path = work / "输入 错误.txt"
                if data is not None:
                    path.write_bytes(data)
                args, source = ["--prompt-file", path.name], f"'{path.name}'"
            row = base.tui_sessions.invoke(client, args, work, env)
            require(row == dict(status=1, stdout="", stderr=f"Error: {source}: {reason}\n"),
                    "wrong input error for " + case)
            require(not model.requests and not any(root.rglob("summary.json")) and
                    not any(root.rglob("*.jsonl")), "invalid prompt reached model or created history")
            return dict(rejection=row, requests=0, journals=0)

        text = dict(type="text", text="请看这张图。")
        blocks = [text, IMAGE]
        if case == "inline":
            args = ["--prompt-json", json.dumps(blocks, ensure_ascii=False)]
        else:
            path = work / "图片 输入.json"
            path.write_text(json.dumps(dict(type="acp", content=blocks), ensure_ascii=False), encoding="utf-8")
            args = ["--prompt-file", path.name]
        sid = send(invoke, work, *args)
        messages, = streams(model)
        expected = [text, dict(type="image_url", image_url=dict(url="data:image/png;base64," + PNG))]
        require(messages[-1] == dict(role="user", content=expected), "image or text changed in transit")
        require(any(root.rglob(sid + ".jsonl")), "image turn missing from journal")
        return dict(user=messages[-1], answer=cli.ANSWER, streams=1)


def resume(acp, case):
    require(__debug__, "interrupted_followup needs Python assertions enabled")
    with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(
            ("127.0.0.1", 0), interrupted_followup.Model) as server:
        acl = ('default_model="unused/disabled"\nimport_accounts=[]\nproviders "unused" { api_key="synthetic" '
               'base_url="http://127.0.0.1:%d/v1" models "disabled" {} }\n' % server.server_port)
        worker = threading.Thread(target=server.serve_forever, args=(.02,), daemon=True)
        worker.start()
        try:
            # Keep fixture progress off the external protocol's stdout.
            with redirect_stdout(sys.stderr):
                interrupted_followup.explicit_resume(acp, Path(tmp), acl, server, case)
            journal, = Path(tmp).rglob("*.jsonl")
            events = [r["type"] for r in base.lines(journal.read_bytes())]
            tools = [m for m in server.messages if m["role"] == "tool"]
            require(events.count("turn.complete") == int(case != "image") and
                    events.count("tool.result") == len(tools), "unexpected recovery journal")
            return dict(events=events, journal=sha(journal), observations=len(tools),
                        tool_messages=cli.digest(tools), cycle_attempts=server.attempts)
        finally:
            server.shutdown()
            worker.join()


def paired_child(parent, acp):
    # Only direct children of our own newly launched CLI, never a process name search.
    if sys.platform.startswith("linux"):
        for listing in Path(f"/proc/{parent}/task").glob("*/children"):
            for child in listing.read_text().split():
                image = Path("/proc") / child / "exe"
                if image.exists() and image.samefile(acp):
                    return int(child)
    elif sys.platform == "darwin":
        lib = ctypes.CDLL("/usr/lib/libproc.dylib")
        pids = (ctypes.c_int * 64)()
        lib.proc_listchildpids(parent, pids, ctypes.sizeof(pids))
        for child in pids:
            if child > 0:
                path = ctypes.create_string_buffer(4096)
                if lib.proc_pidpath(child, path, len(path)) > 0 and os.path.samefile(path.value, acp):
                    return child
    raise RuntimeError("expected this CLI's paired ACP child")


def terminal(client):
    with base.fixture(client) as (root, work, env, model, _):
        master, slave = os.openpty()
        try:
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 28, 100, 0, 0))
            saved = termios.tcgetattr(slave)
            runs = []
            for interrupt in (True, False):
                raw = bytearray()
                deadline = time.monotonic() + 30
                with subprocess.Popen([client, "--fullscreen"], stdin=slave, stdout=slave, stderr=slave,
                                      env=env, cwd=work, start_new_session=True) as proc:
                    def receive(*markers):
                        offset = len(raw)
                        while time.monotonic() < deadline:
                            if select.select([master], [], [], .1)[0]:
                                raw.extend(os.read(master, 65536))
                                if markers and all(raw.find(m, offset) >= 0 for m in markers):
                                    return
                            elif proc.poll() is not None:
                                break
                        require(not markers and proc.poll() is not None, f"missing terminal transition {markers}")

                    try:
                        receive(b"mock/gpt", b"\x1b[?1049h")
                        require(proc.poll() is None and termios.tcgetattr(slave) != saved, "TUI not live")
                        child = paired_child(proc.pid, client.with_name("aster-acp"))
                        if interrupt:
                            summary, = (root / ".aster/sessions").glob("*/*/summary.json")
                            sid = summary.parent.name.encode()
                            # Exhaust the three idle reconnects before checking the fatal close.
                            for _ in range(3):
                                os.kill(child, signal.SIGTERM)
                                receive(b"Session restored.")
                                replacement = paired_child(proc.pid, client.with_name("aster-acp"))
                                require(child != replacement, "original ACP still running")
                                child = replacement
                                os.write(master, b"/session-info\r")
                                receive(b"Session Info", sid)
                                os.write(master, b"\x1b")
                                receive(b"Type a message")
                            os.kill(child, signal.SIGTERM)
                        else:
                            os.write(master, b"/exit\r")
                        receive()
                        require(proc.poll() == int(interrupt), "unexpected TUI exit status")
                    finally:
                        if proc.poll() is None:
                            proc.kill()
                require(termios.tcgetattr(slave) == saved and b"\x1b[?1049l" in raw and
                        (b"Aster: ACP connection closed" in raw) == interrupt, "terminal recovery failed")
                runs.append(dict(status=proc.returncode, restored=True, screen=hashlib.sha256(raw).hexdigest()))
            require(not model.requests, "idle terminal contacted provider")
            return dict(same_pty=runs)
        finally:
            os.close(slave)
            os.close(master)


def measure(pair, name):
    group, case = name.split(":")
    if group == "resume":
        return resume(pair / "aster-acp", case)
    client = pair / "aster"
    if group == "titles":
        return titles(client)
    if group == "terminal":
        return terminal(client)
    return prompt(client, group, case)


def drive(pair, path):
    base.emit(type="initialized", name="aster-k-recovery", protocol=0, stall_timeout_ms=180000)
    pending, completed, receipts = ACTIONS.copy(), [], []
    with path.open("x", encoding="utf-8") as log:
        while True:
            base.emit(type="state", state=dict(pending=pending, completed=completed, receipts=receipts))
            event = json.loads(input())
            if event["type"] == "terminate":
                require(not pending, "incomplete trial")
                return
            name = event["action"]
            require(event["type"] == "apply_action" and name in pending, "invalid recovery action")
            try:
                row = dict(action=name, result=measure(pair, name))
            except Exception as error:
                print(json.dumps(dict(action=name, error=type(error).__name__)), file=log, flush=True)
                raise
            print(json.dumps(row, ensure_ascii=False), file=log, flush=True)
            pending.remove(name)
            completed.append(name)
            receipts.append(cli.digest(row))


def audit_run(out, n, env):
    trace, log, receipts = [out / f"{n}.{ext}" for ext in ("trace", "log", "jsonl")]
    for path in (trace, log, receipts):
        require(path.is_file() and not path.is_symlink(), "missing or linked artifact")
    require(0 < trace.stat().st_size < 16 * 1024 * 1024, "invalid trace size")
    decoded = subprocess.run([engine(), "trace", "--json", trace], timeout=60,
                             env=env, check=True, capture_output=True)
    require(not decoded.stderr, "damaged or incomplete trace")
    records = base.lines(decoded.stdout)
    rows = base.lines(receipts.read_bytes())
    require(len(rows) == len(ACTIONS) and len(records) == len(rows) + 1, "incomplete recovery trial")
    order, digests, available = [], [], set()
    for i, record in enumerate(records):
        meta = record["metadata"]
        name = None
        choices = {key for key, _ in meta["actions_available"]}
        if i:
            row = rows[i - 1]
            name = row["action"]
            require(set(row) == {"action", "result"} and row["result"] and
                    name in ACTIONS and name not in order, "invalid recovery receipt")
            require(available - choices == {meta["action_taken"]}, "wrong action consumed")
            order.append(name)
            digests.append(cli.digest(row))
        available = choices
        pending = [key for key in ACTIONS if key not in order]
        require(len(choices) == len(meta["actions_available"]) == len(pending), "missing choices")
        require(record["index"] == i and meta["action"] == name and not meta["violations"] and
                meta["state"] == dict(pending=pending, completed=order, receipts=digests) and
                len(meta["snapshots"]) == 1 and meta["snapshots"][0]["name"] == "state" and
                meta["snapshots"][0]["value"] == meta["state"], f"trace or receipt mismatch at {i}")
    return dict(trace=sha(trace), log=sha(log), receipts=sha(receipts),
                order=cli.digest(order), actions=len(rows), states=len(records))


def run(pair, out, audit, jobs):
    inputs = manifest(pair)
    if not audit:
        out.mkdir(mode=0o700, parents=True)
        base.save(out / "inputs.json", inputs)
    require(json.loads((out / "inputs.json").read_bytes(), object_pairs_hook=cli.unique) == inputs,
            "recorded inputs changed")

    def trial(n):
        with tempfile.TemporaryDirectory(dir=out) as tmp:
            env = dict(HOME=tmp, TMPDIR=tmp, PATH="/usr/bin:/bin", LANG="C.UTF-8", RUST_LOG="warn")
            if not audit:
                cmd = [engine(), "external", "test", "--specification", SPEC, "--exit-on-violation",
                       "--time-limit", "10m", "--output-path", out / f"{n}.trace",
                       "--", sys.executable, "-Bu", DRIVER, "--pair", pair, "--driver", out / f"{n}.jsonl"]
                with (out / f"{n}.log").open("xb") as log:
                    subprocess.run(cmd, timeout=660, cwd=ROOT, env=env, check=True,
                                   stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
            result = audit_run(out, n, env)
            print(f"Recovery trial {n} verified {len(ACTIONS)} operations", flush=True)
            return result

    with ThreadPoolExecutor(max_workers=jobs) as pool:
        results = list(pool.map(trial, range(1, RUNS + 1)))
    require(len({r["order"] for r in results}) == RUNS, "repeated trial ordering")
    require(manifest(pair) == inputs, "inputs changed during the run")
    report = dict(inputs=sha(out / "inputs.json"), runs=results, release_eligible=False,
                  groups={k: len(v) for k, v in GROUPS.items()})
    path = out / "report.json"
    if audit:
        require(json.loads(path.read_bytes(), object_pairs_hook=cli.unique) == report, "audit report mismatch")
    else:
        base.save(path, report)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pair", required=True, type=Path)
    parser.add_argument("--out", type=Path)
    parser.add_argument("--audit", action="store_true")
    parser.add_argument("--jobs", type=int, choices=range(1, RUNS + 1), default=RUNS)
    parser.add_argument("--driver", type=Path, help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.driver:
        drive(args.pair.resolve(strict=True), args.driver)
    elif args.out:
        run(args.pair.resolve(strict=True), args.out.resolve(), args.audit, args.jobs)
    else:
        parser.error("--out is required")
