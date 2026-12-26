"""Compare real default-screen PTYs before and after editing an unsent draft.

Both arms get an empty home and workspace at identical paths, a single
loopback endpoint, and the same UTF-8 input. Capture the first complete
welcome frame and the unsent draft after the session startup timer clears.
Acceptance compares the entire vt100 state after each synchronized update
and at the end of each checkpoint, without masks or text rewriting.
With --turn, submit the draft and observe the first and final response chunks.
Hold the second SSE event until the first is visible in the PTY. Only hashes,
geometry and difference counts are retained.
"""
import argparse
import fcntl
import hashlib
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
from types import SimpleNamespace

from candidate import dump
from live_cli import identity, require, stop_client, verify_child
import replay
from toolchain import TARGET, sha
import tui_frames


SIZES = [(20, 60), (24, 80), (40, 120)]
DRAFT = "Frame7界"
CHECKPOINTS = [("startup", "Aster", 45), ("typed", DRAFT, 5)]
RESPONSE = [("stream", replay.CHUNKS[0], 15), ("reply", replay.CHUNKS[-1].strip(), 10)]


class SteppedModel(replay.Model):
    """Preserve the reference model's bytes while controlling SSE delivery."""

    def do_POST(self):
        stream = self.wfile
        observed = self.server.observed

        def write(data):
            end = data.find(b"\n\ndata: ")
            if end < 0:
                return stream.write(data)
            stream.write(data[:end + 2])
            stream.flush()
            if not observed.wait(20):
                return len(data)
            stream.write(data[end + 2:])
            return len(data)

        self.wfile = SimpleNamespace(write=write, flush=stream.flush)
        try:
            super().do_POST()
        finally:
            self.wfile = stream


def observe(observer, stream, rows, cols):
    data = struct.pack(">HHI", rows, cols, len(stream)) + stream
    return json.loads(subprocess.check_output([observer], input=data, timeout=10))


def capture(observer, client, root, port, rows, cols, observed_chunk=None):
    home, work = root / "home", root / "workspace"
    home.mkdir()
    work.mkdir()
    env = replay.test_environment(home, port)
    env.update(TERM="xterm-256color", COLORTERM="truecolor", LANG="en_US.UTF-8",
               ASTER_HOME=str(home / ".aster"), GROK_HOME=str(home / ".aster"),
               ASTER_DISABLE_CODEX_ACCOUNT="1", ASTER_DISABLE_QUARK_ACCOUNT="1")
    master, slave = os.openpty()
    proc = None
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
        proc = subprocess.Popen([client], cwd=work, env=env, stdin=slave, stdout=slave,
                                stderr=slave, start_new_session=True)
        os.close(slave)
        slave = None
        data, records, screens = bytearray(), [], []
        for name, marker, seconds in CHECKPOINTS + (RESPONSE if observed_chunk else []):
            start = len(data)
            if name == "typed":
                keys = DRAFT.encode("utf-8")
                require(os.write(master, keys) == len(keys), "incomplete input")
            elif name == "stream":
                require(os.write(master, b"\r") == 1, "incomplete submit")
            elif name == "reply":
                observed_chunk.set()
            end = time.monotonic() + seconds
            observed = start
            while time.monotonic() < end:
                require(proc.poll() is None, "client exited before " + name)
                if select.select([master], [], [], .05)[0]:
                    block = os.read(master, 65536)
                    require(block and len(data) + len(block) <= tui_frames.MAX_BYTES, "PTY EOF or limit")
                    at = len(data)
                    data.extend(block)
                    for query, reply in ((b"\033[6n", b"\033[1;1R"), (b"\033[c", b"\033[?1;2c")):
                        for _ in range(data.count(query, max(0, at - len(query) + 1))):
                            os.write(master, reply)
                    # A PTY read can split a frame midway through the status bar.
                    # Wait for the synchronized update end or a quiet read.
                    if not data.endswith(b"\033[?2026l"):
                        continue
                if observed == len(data) or data.rfind(b"\033[?2026h") > data.rfind(b"\033[?2026l"):
                    continue
                screen = observe(observer, data, rows, cols)
                observed = len(data)
                lines = ["".join(c["text"] or " " for c in row["cells"] if not c["continuation"])
                         for row in screen["rows"]]
                if name == "typed" and any("Starting session" in line for line in lines):
                    continue
                ready = name in ("stream", "reply") or not screen["hidden"]
                if screen["alternate"] and ready and any(marker in line for line in lines):
                    screens.append(screen)
                    records.append(dict(event=name, rows=rows, columns=cols, bytes_hex=data[start:].hex()))
                    break
            else:
                raise ValueError("timeout waiting for " + name)
        require(verify_child(proc.pid, client.with_name("aster-acp")), "paired ACP child missing")
        return records, screens, hashlib.sha256(data).hexdigest()
    finally:
        if observed_chunk:
            observed_chunk.set()
        if slave is not None:
            os.close(slave)
        if proc is not None:
            stop_client(proc)
        os.close(master)


def trial(observer, clients, rows, cols, root, model, turn):
    arms, snapshots = {}, {}
    for arm, client in clients.items():
        model.requests = []
        model.observed = threading.Event() if turn else None
        try:
            records, screens, digest = capture(observer, client, root, model.server_port, rows, cols, model.observed)
            if turn:
                streams = [r for r in model.requests if r.get("stream") is True]
                require(len(streams) == 1 and streams[0]["messages"][-1] == dict(role="user", content=DRAFT),
                        "expected one generation of the submitted draft")
            else:
                require(not model.requests, "unexpected model request for unsent draft")
            snapshots[arm] = records, screens
            arms[arm] = dict(pty_sha256=digest, cursor=[s["cursor"] for s in screens], acp_child=True)
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            arms[arm] = dict(error=str(error))
        arms[arm]["requests"] = len(model.requests)
        for name in ("home", "workspace"):
            (root / name).rename(root / (name + "-" + arm))
    row = dict(rows=rows, columns=cols, arms=arms, frames=[])
    if len(snapshots) == 2:
        a, b = snapshots["A"], snapshots["B"]
        comparison = tui_frames.compare(observer, a[0], b[0])
        updates = [tui_frames.synchronized(observer, records) for records in (a[0], b[0])]
        for frame, left, right, first, second in zip(comparison["frames"], a[1], b[1], *updates, strict=True):
            frame.update(baseline_updates=first, candidate_updates=second,
                         sequence_equal=bool(first) and first == second and frame["equal"])
            frame["changed_fields"] = sorted(k for k in left if left[k] != right[k])
            frame["changed_cells"] = sum(x != y for r, s in zip(left["rows"], right["rows"], strict=True)
                                         for x, y in zip(r["cells"], s["cells"], strict=True))
            row["frames"].append(frame)
    return row


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--turn", action="store_true")
    for name in ("anchor", "baseline", "candidate", "out"):
        parser.add_argument("--" + name, type=Path, required=True)
    args = parser.parse_args()
    clients = {k: (folder / "aster").resolve(strict=True)
               for k, folder in (("A", args.baseline), ("B", args.candidate))}
    arms = {k: identity(v) for k, v in clients.items()}
    args.out.mkdir(parents=True, mode=0o700)
    passed = measured = checkpoint_passed = 0
    checkpoints = CHECKPOINTS + (RESPONSE if args.turn else [])
    handler = SteppedModel if args.turn else replay.Model
    with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(("127.0.0.1", 0), handler) as model:
        observer = Path(tmp) / "frames"
        tui_frames.build_observer(args.anchor, observer)
        dump(args.out / "manifest.json", dict(schema="aster.k.tui-visual.v1", target=TARGET, arms=arms,
             anchor=sha(args.anchor), observer=sha(observer), source=sha(tui_frames.SOURCE),
             script=sha(Path(__file__)), comparison=sha(Path(tui_frames.__file__)), fixture=sha(Path(replay.__file__)),
             rows_columns=SIZES, checkpoints=checkpoints, scope=__doc__, release_eligible=False))
        threading.Thread(target=model.serve_forever, daemon=True).start()
        try:
            with (args.out / "trials.jsonl").open("x", encoding="utf-8", newline="\n") as log:
                for rows, cols in SIZES:
                    root = Path(tmp).resolve() / f"{cols}x{rows}"
                    root.mkdir()
                    row = trial(observer, clients, rows, cols, root, model, args.turn)
                    measured += len(row["frames"])
                    checkpoint_passed += sum(item["equal"] for item in row["frames"])
                    passed += sum(item["sequence_equal"] for item in row["frames"])
                    log.write(json.dumps(row, ensure_ascii=False) + "\n")
                    log.flush()
                    print(cols, rows, row["arms"], [f["changed_cells"] for f in row["frames"]], flush=True)
        finally:
            model.shutdown()
    require(arms == {k: identity(v) for k, v in clients.items()}, "CLI pair changed during replay")
    total = len(SIZES) * len(checkpoints)
    dump(args.out / "report.json", dict(manifest=sha(args.out / "manifest.json"),
         trials=sha(args.out / "trials.jsonl"), total=total, passed=passed, different=measured - passed,
         checkpoint_passed=checkpoint_passed, unmeasured=total - measured, release_eligible=False))
    if passed != total:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
