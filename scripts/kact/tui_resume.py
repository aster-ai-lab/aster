"""Exercise real fullscreen session creation and resume across two native CLI pairs."""
import argparse
from datetime import datetime
import fcntl
from http.server import ThreadingHTTPServer
import json
import os
from pathlib import Path
import queue
import struct
import subprocess
import tempfile
import termios
import threading
import time

from candidate import dump
from live_cli import identity, require, stop_client, verify_child
from live_tui import build_observer
import replay
from toolchain import ROOT, sha
from tui_cli_checks import digest, read_uuid, unique
import tui_perf


def turn(client, work, env, observer, args, question, previous):
    master, slave = os.openpty()
    proc = pump = None
    stop = threading.Event()
    packets = queue.Queue(maxsize=512)
    stream = bytearray()

    def visible(text, count=1):
        end = time.monotonic() + 15
        while time.monotonic() < end and not stop.is_set() and proc.poll() is None:
            try:
                _, block = packets.get(timeout=.1)
            except queue.Empty:
                continue
            stream.extend(block)
            frame = subprocess.check_output([observer, *map(str, tui_perf.SIZE)], input=stream, timeout=5)
            if frame.decode("utf-8").count(text) >= count:
                return frame.decode("utf-8")
        raise ValueError(f"Missing visible text: {text!r} x {count}")

    try:
        before = termios.tcgetattr(slave)
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", *tui_perf.SIZE, 0, 0))
        proc = subprocess.Popen([client, "--fullscreen", *args], cwd=work, env=env, stdin=slave,
                                stdout=slave, stderr=slave, start_new_session=True)
        pump = threading.Thread(target=tui_perf.reader, args=(master, packets, stop), daemon=True)
        pump.start()
        if previous:
            require(previous in visible(tui_perf.ANSWER), "missing prior user message in restored transcript")
        else:
            visible("Aster")
        require(not termios.tcgetattr(slave)[3] & termios.ECHO, "echo still enabled")
        os.write(master, question.encode("utf-8"))
        visible(question)
        os.write(master, b"\r")
        require(question in visible(tui_perf.ANSWER, 2 if previous else 1), "missing new user message")
        require(verify_child(proc.pid, client.with_name("aster-acp")), "wrong ACP child")
        time.sleep(.25)
        os.write(master, b"\x03")
        try:
            proc.wait(timeout=.3)
        except subprocess.TimeoutExpired:
            os.write(master, b"\x03")
            proc.wait(timeout=5)
        require(proc.returncode == 0 and termios.tcgetattr(slave) == before, "unclean terminal exit")
    finally:
        stop.set()
        if pump:
            pump.join(timeout=1)
        if proc:
            stop_client(proc)
        os.close(master)
        os.close(slave)


def crossover(order, clients, observer, selection):
    with tempfile.TemporaryDirectory(prefix="Aster 终端 ") as tmp, \
            ThreadingHTTPServer(("127.0.0.1", 0), replay.Model) as model:
        model.requests = []
        home = Path(tmp).resolve()
        work = home / "工作区 Project"
        work.mkdir()
        env = replay.test_environment(home, model.server_port)
        env.update(TERM="xterm-256color", COLORTERM="truecolor", LANG="en_US.UTF-8")
        threading.Thread(target=model.serve_forever, args=(.02,), daemon=True).start()
        try:
            sid = previous = None
            expected, projections = [], []
            for index, arm in enumerate(order):
                question = f"Check{index + 1}界"
                args = [] if not sid else (["--resume", sid] if selection == "uuid" else ["--continue"])
                turn(clients[arm], work, env, observer, args, question, previous)
                expected.append(("user", question))
                calls = [req for req in model.requests if req.get("stream") is True]
                require(len(calls) == index + 1, "missing or duplicate generation")
                messages = [(m["role"], m["content"]) for m in calls[-1]["messages"] if m["role"] != "system"]
                require(messages == expected, "model history changed")
                expected.append(("assistant", "".join(replay.CHUNKS)))
                previous = question
                files = list((home / ".aster/sessions").glob("*/*/summary.json"))
                require(len(files) == 1, "missing or duplicate session summary")
                path = files[0]
                current = read_uuid(path.parent.name)
                require(not sid or sid == current, "changed session id")
                sid = current
                summary = json.loads(path.read_bytes(), object_pairs_hook=unique)
                require(summary.pop("info") == dict(id=sid, cwd=str(work)), "incorrect session association")
                require(summary.pop("grok_home") == str(home / ".aster"), "incorrect product home")
                for field in ("created_at", "updated_at"):
                    require(datetime.fromisoformat(summary.pop(field)).tzinfo is not None, "invalid time")
                projections.append(digest([summary, sorted(p.name for p in path.parent.iterdir())]))
            return projections
        finally:
            model.shutdown()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("anchor", "baseline", "candidate", "out"):
        parser.add_argument("--" + key, type=Path, required=True)
    args = parser.parse_args()
    clients = {arm: (folder / "aster").resolve(strict=True)
               for arm, folder in (("A", args.baseline), ("B", args.candidate))}
    inputs = {key: identity(client) for key, client in clients.items()}
    args.out.mkdir(parents=True, mode=0o700)
    passed = total = 0
    with tempfile.TemporaryDirectory() as tmp:
        observer = Path(tmp) / "viewport"
        build_observer(args.anchor, observer)
        dump(args.out / "manifest.json", dict(schema="aster.k.tui-resume.v1", arms=inputs,
             observer=sha(observer), observer_source=sha(ROOT / "k/verification/tui/viewport.rs"),
             anchor=sha(args.anchor), script=sha(Path(__file__)), fixture=sha(Path(replay.__file__)),
             transport=sha(Path(tui_perf.__file__)), release_eligible=False))
        with (args.out / "trials.jsonl").open("x", encoding="utf-8", newline="\n") as log:
            for selection in ("uuid", "continue"):
                control = None
                for order in ("AA", "AB", "BA", "BB"):
                    row = dict(order=order, selection=selection, ok=False)
                    try:
                        rows = crossover(order, clients, observer, selection)
                        if order == "AA":
                            control = rows
                        row.update(projection_sha256=rows, ok=rows == control)
                    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
                        row.update(error=str(error))
                    log.write(json.dumps(row) + "\n")
                    log.flush()
                    passed += row["ok"]
                    total += 1
                    print(order, selection, row.get("error", row["ok"]), flush=True)
    require(inputs == {key: identity(client) for key, client in clients.items()}, "pair changed")
    dump(args.out / "report.json", dict(total=total, passed=passed, release_eligible=False,
         trials=sha(args.out / "trials.jsonl"), manifest=sha(args.out / "manifest.json")))
    if passed != total:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
