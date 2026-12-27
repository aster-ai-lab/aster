"""Compare real fullscreen follow-up keystrokes over two held loopback SSE streams.

Check exact user history and completed assistant messages in both requests,
including whether the second stream reached its first chunk before the first
was released. The latter is a bounded observation, not a latency benchmark.
PTY markers synchronize input. This does not attest to frame or pixel parity.
"""
import argparse
import hashlib
from http.server import ThreadingHTTPServer
import json
import os
from pathlib import Path
import queue
import shutil
import struct
import subprocess
import tempfile
import threading
import time

from candidate import dump
from live_cli import require, stop_client, verify_child
import replay
from toolchain import EXE, ROOT, sha
from tui_doctor import identify
import tui_perf

if os.name == "posix":
    import fcntl
    import termios
    from tui_visual import SteppedModel


SEND_NOW = b"\x1b[13;5u"
UP = b"\x1b[A"
FIRST = "first"
DRAFT = "draft"
EDIT = b"e-fix"
CASES = {
    "queue": ([b"draft\r"], DRAFT, False),
    "queue-edit": ([b"draft\r", UP, EDIT + b"\r"], "draft-fix", False),
    "interject": ([b"correction" + SEND_NOW], "correction", True),
    "queue-interject": ([b"draft\r", SEND_NOW], DRAFT, True),
    "queue-edit-interject": ([b"draft\r", UP, EDIT + SEND_NOW], "draft-fix", True),
}
EARLY_SECONDS = 4


class Gates:
    """SteppedModel calls wait just after flushing each stream's first chunk."""

    def __init__(self):
        self.started = [threading.Event(), threading.Event()]
        self.release = [threading.Event(), threading.Event()]
        self.timeout = threading.Event()
        self.lock = threading.Lock()
        self.count = 0

    def wait(self, timeout):
        with self.lock:
            index = self.count
            self.count += 1
        if index >= len(self.started):
            return True
        self.started[index].set()
        if not self.release[index].wait(timeout):
            self.timeout.set()
            return False
        return True


def history(requests, case):
    streams = [item for item in requests if item.get("stream") is True]
    _, last, immediate = CASES[case]
    users = []
    turns = []
    for body in streams:
        messages = [(m.get("role"), m.get("content")) for m in body["messages"] if m.get("role") != "system"]
        turns.append(messages)
        users.append([text for role, text in messages if role == "user"])
    previous = [("user", FIRST)]
    completion = [] if immediate else [("assistant", "".join(replay.CHUNKS))]
    expected = [previous, previous + completion + [("user", last)]]
    faults = []
    if len(streams) != 2 or any(item.get("model") != "gpt" for item in streams):
        faults.append("stream-count-or-model")
    if users != [[FIRST], [FIRST, last]]:
        faults.append("user-history")
    if turns != expected:
        faults.append("turn-history")
    return dict(streams=len(streams), user_history=users, faults=faults,
                history_sha256=hashlib.sha256(json.dumps(turns, ensure_ascii=False).encode()).hexdigest())


def emitted(data, marker):
    # The Rust backend emits an explicit cursor move after each wide glyph.
    if marker != replay.CHUNKS[0].encode():
        return marker in data
    start = 0
    for glyph in replay.CHUNKS[0]:
        encoded = glyph.encode()
        index = data.find(encoded, start)
        if index < 0:
            return False
        start = index + len(encoded)
    return True


def interact(client, workspace, env, gates, case, row):
    master, slave = os.openpty()
    proc = pump = None
    stop = threading.Event()
    packets = queue.Queue(maxsize=512)
    raw = bytearray()

    def send(keys):
        require(os.write(master, keys) == len(keys), "short PTY write")

    def expect(label, *markers):
        deadline = time.monotonic() + 15
        while not stop.is_set() and time.monotonic() < deadline:
            try:
                _, block = packets.get(timeout=.1)
            except queue.Empty:
                if proc.poll() is not None:
                    break
                continue
            raw.extend(block)
            if any(emitted(raw[offset:], marker) for marker in markers):
                return
        raise ValueError("missing " + label)

    try:
        before = termios.tcgetattr(slave)
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", *tui_perf.SIZE, 0, 0))
        proc = subprocess.Popen([client, "--fullscreen"], cwd=workspace, env=env,
                                stdin=slave, stdout=slave, stderr=slave, start_new_session=True)
        pump = threading.Thread(target=tui_perf.reader, args=(master, packets, stop), daemon=True)
        pump.start()
        offset = 0
        expect("model", b"mock/gpt")
        require(b"\x1b[?1049h" in raw and b"\x1b[?2004h" in raw and
                not termios.tcgetattr(slave)[3] & termios.ECHO, "terminal initialization")
        offset = len(raw)
        send(FIRST.encode() + b"\r")
        expect("first response", replay.CHUNKS[0].encode())
        require(gates.started[0].is_set() and not gates.started[1].is_set(), "unexpected first stream")
        require(verify_child(proc.pid, client.with_name("aster-acp" + EXE)), "unverified ACP child")
        steps, _, immediate = CASES[case]
        for keys in steps:
            offset = len(raw)
            send(keys)
            if keys == b"draft\r":
                expect("queue", b"Queued", b"1 queued")
            elif keys == UP:
                expect("queue selection", b"draft")
            elif keys == EDIT + b"\r":
                expect("saved queue", b"Queue a", b"1 queued")
        row["second_while_held"] = gates.started[1].wait(EARLY_SECONDS if immediate else 0)
        gates.release[0].set()
        require(gates.started[1].wait(15), "missing second stream")
        offset = len(raw)
        expect("second response", replay.CHUNKS[0].encode())
        offset = len(raw)
        gates.release[1].set()
        expect("second completion", replay.CHUNKS[-1].strip().encode())
        expect("idle", b"Add a")
        offset = len(raw)
        send(b"\x03")
        try:
            proc.wait(timeout=.3)
        except subprocess.TimeoutExpired:
            send(b"\x03")
        expect("leave alternate screen", b"\x1b[?1049l")
        row["exit"] = proc.wait(timeout=10)
        stop.set()
        pump.join(timeout=1)
        while not packets.empty():
            raw.extend(packets.get_nowait()[1])
        row["restored"] = (termios.tcgetattr(slave) == before and
                           all(raw.rfind(mode + b"l") > raw.rfind(mode + b"h")
                               for mode in (b"\x1b[?1049", b"\x1b[?2004")))
    finally:
        for event in gates.release:
            event.set()
        stop.set()
        if pump:
            pump.join(timeout=1)
        if proc:
            stop_client(proc)
        os.close(master)
        os.close(slave)
        row["pty_sha256"] = hashlib.sha256(raw).hexdigest()


def measure(client, workspace, case):
    class Model(SteppedModel):
        def do_POST(self):
            try:
                super().do_POST()
            except (BrokenPipeError, ConnectionResetError):
                # The interrupted first request may close before the final SSE write.
                self.server.disconnects += 1

    row = dict(exit=None, restored=False, second_while_held=None)
    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as server:
        server.requests, server.observed, server.disconnects = [], Gates(), 0
        env = replay.test_environment(workspace, server.server_port)
        env.update(TERM="xterm-256color", LANG="en_US.UTF-8", ASTER_DISABLE_CODEX_ACCOUNT="1")
        threading.Thread(target=server.serve_forever, args=(.02,), daemon=True).start()
        try:
            interact(client, workspace, env, server.observed, case, row)
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            row["error"] = str(error) if isinstance(error, ValueError) else type(error).__name__
        finally:
            server.shutdown()
        row.update(history(server.requests, case))
        row["disconnects"] = server.disconnects
        if "error" in row or server.observed.timeout.is_set() or server.observed.count != 2:
            row["faults"].append("delivery")
        if row["exit"] != 0 or not row["restored"]:
            row["faults"].append("terminal")
    return row


def differences(rows):
    changed = [field for field in ("streams", "user_history", "history_sha256", "second_while_held", "exit", "restored")
               if rows["A"][field] != rows["B"][field]]
    return changed + [arm + "-contract" for arm, result in rows.items() if result["faults"]]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("baseline", "candidate", "out"):
        parser.add_argument("--" + name, type=Path, required=True)
    args = parser.parse_args()
    if os.name != "posix":
        parser.error("Requires a native POSIX PTY")
    clients = {arm: (folder / ("aster" + EXE)).resolve(strict=True)
               for arm, folder in (("A", args.baseline), ("B", args.candidate))}
    inputs = {arm: identify(client) for arm, client in clients.items()}
    args.out.mkdir(mode=0o700, parents=True)
    cases = {case: dict(keys=[k.hex() for k in keys], followup=last, immediate=immediate)
             for case, (keys, last, immediate) in CASES.items()}
    dump(args.out / "manifest.json", dict(schema="aster.k.tui-followup.v1", arms=inputs, cases=cases,
         script=sha(Path(__file__)), comparison=__doc__, size=tui_perf.SIZE, first=FIRST,
         early_seconds=EARLY_SECONDS, sources={name: sha(ROOT / "scripts/kact" / name) for name in
             ("tui_perf.py", "tui_visual.py", "tui_doctor.py", "replay.py", "live_cli.py")}, release_eligible=False))
    failed, faults = [], []
    with (args.out / "trials.jsonl").open("x", encoding="utf-8", newline="\n") as log:
        for case in CASES:
            rows = {}
            with tempfile.TemporaryDirectory(prefix="Aster follow-up ") as directory:
                work = Path(directory).resolve() / "workspace"
                for arm, client in clients.items():
                    work.mkdir()
                    rows[arm] = measure(client, work, case)
                    shutil.rmtree(work)
            changed = differences(rows)
            if changed:
                failed.append(case)
            if any(row["faults"] for row in rows.values()):
                faults.append(case)
            print(case, changed or "ok", flush=True)
            log.write(json.dumps(dict(case=case, **rows, differences=changed, equal=not changed)) + "\n")
            log.flush()
    require(inputs == {arm: identify(client) for arm, client in clients.items()}, "CLI pair changed during test")
    dump(args.out / "report.json", dict(manifest=sha(args.out / "manifest.json"),
         trials=sha(args.out / "trials.jsonl"), total=len(CASES), passed=len(CASES) - len(failed), failed=failed,
         contract_faults=faults, same_pair=inputs["A"] == inputs["B"], release_eligible=False))
    if failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
