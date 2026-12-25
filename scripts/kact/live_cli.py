"""End-to-end checks through the actual installed-layout TUI executable.

No ACP binary override. Both arms must discover a matched sibling themselves.
All prompts and files are synthetic. Terminal screens and auth are never saved.
"""
import argparse
import contextlib
import json
import os
from pathlib import Path
import re
import select
import signal
import struct
import subprocess
import sys
import tempfile
import time
import unicodedata

import kimi
from candidate import dump, output
from paired_report import units
from paired_run import now, ms, utc
from toolchain import sha, EXE

READ = ("Use the read tool to read sample.txt. Reply with just the project_code value from the file. "
        "Do not run commands, write files, or use other tools.")
RECALL = ("What project code did you just read? The file is no longer available. "
          "Reply with only the value from this conversation. Do not call tools.")
COMBINE = ("Read sample.txt with the read tool. Return just the values of zone and batch joined with a hyphen. "
           "Do not use commands or any other tool. No Markdown.")
STRUCTURED = ("Use the read tool to read sample.txt. Report the project_code and numerical batch in the "
              "requested JSON object. Do not run commands, write files or use any other tools.")
SCHEMA = dict(type="object", required=["project_code", "batch"], additionalProperties=False,
              properties=dict(project_code=dict(type="string"), batch=dict(type="integer")))


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def answer_digests(text):
    normalized = unicodedata.normalize("NFC", text.strip())
    return dict(answer_sha256=kimi.digest(normalized.encode()),
                compact_sha256=kimi.digest(re.sub(r"\s+", "", normalized).encode()))


def verify_child(pid, agent):
    # Match a descendant's executable image, without inspecting arguments,
    # access tokens, or any per-process environment variables.
    records = subprocess.check_output(["ps", "-axo", "pid=,ppid=,comm="], timeout=5).decode(errors="replace")
    parents = {}
    hits = []
    for record in records.splitlines():
        fields = record.strip().split(None, 2)
        if len(fields) == 3 and fields[0].isdigit() and fields[1].isdigit():
            ident, parent, name = fields
            parents[int(ident)] = int(parent)
            if name.endswith(agent.name):
                hits.append((int(ident), name))
    for child, command in hits:
        parent = child
        for _ in range(32):
            parent = parents.get(parent)
            if not parent:
                break
            if parent == pid:
                path = Path("/proc") / str(child) / "exe" if sys.platform.startswith("linux") else Path(command)
                if path.is_file() and path.samefile(agent):
                    return True
                break
    return False


def identity(client):
    binary = client.with_name("aster-acp" + EXE)
    stamp = output(client, "--build-id")
    require(stamp.startswith("aster-cli-pair-v1:") and output(binary, "--build-id") == stamp, "pair_mismatch")
    return dict(build_id=stamp, client_sha256=sha(client), acp_sha256=sha(binary))


@contextlib.contextmanager
def metered(root, env, row, prompt):
    # Expose just one selected connection to the test profile. The relay reads
    # the real HTTPS endpoint and key from the user's ACL on every launch.
    with kimi.Meter() as meter:
        config = meter.overlay(root)
        with config.open("a", encoding="utf-8") as stream:
            stream.write(f'default_model = "{kimi.SELECTED}"\n')
        meter.start(dict(prompt=prompt))
        start = now()
        try:
            yield env | dict(ASTER_CONFIG=str(config), GROK_HOME=env["ASTER_HOME"]), meter
        finally:
            row["elapsed_ms"] = ms(start)
            calls = meter.stop()
            row["requests"] = calls
            row["cost_classes"] = units(calls)
            config.unlink()
    require(all(not x.get("model_changed") and x.get("model") == kimi.MODEL for x in calls), "wrong_request_model")
    streams = [x for x in calls if x.get("stream") and x.get("status") == 200]
    require(streams and any(x.get("has_prompt") for x in streams)
            and all(x.get("returned_model") == kimi.MODEL for x in streams)
            and streams[-1].get("finish") == "stop", "missing_live_completion")
    row["http_failures"] = sum(x.get("status") != 200 for x in calls)


def stop_client(proc):
    if proc.poll() is not None:
        return
    if os.name == "posix":
        with contextlib.suppress(ProcessLookupError):
            os.killpg(proc.pid, signal.SIGTERM)
    else:
        proc.terminate()
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        if os.name == "posix":
            with contextlib.suppress(ProcessLookupError):
                os.killpg(proc.pid, signal.SIGKILL)
        else:
            proc.kill()
        proc.wait(timeout=5)


def headless(client, env, work, row, resume=None):
    typed = row["path"] == "structured"
    prompt = STRUCTURED if typed else RECALL if resume else READ
    command = [client, "--model", kimi.SELECTED, "--output-format", "json"]
    if typed:
        command += ["--json-schema", json.dumps(SCHEMA, separators=(",", ":"))]
    if resume:
        command += ["--resume", resume]
    with metered(work.parent, env, row, prompt) as (profile, _):
        proc = subprocess.Popen([*command, "-p", prompt], cwd=work, env=profile, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
        try:
            stdout, stderr = proc.communicate(timeout=120)
        finally:
            stop_client(proc)
        row.update(exit=proc.returncode, stdout_bytes=len(stdout), stderr_bytes=len(stderr))
        require(proc.returncode == 0, "cli_exit")
        reply = json.loads(stdout)
        require(reply["stopReason"] == "end_turn", "wrong_stop")
        if typed:
            expected = dict(project_code="sapphire-7317", batch=3047)
            require(reply.get("structuredOutput") == expected and not reply.get("structuredOutputError"),
                    "missing_structured_result")
            require(json.loads(reply["text"]) == expected, "wrong_raw_answer")
            row["structured_keys"] = sorted(expected)
        else:
            require(reply["text"].strip() == "sapphire-7317", "wrong_cli_answer")
        sid = reply["sessionId"]
        require(sid and (not resume or sid == resume), "session_changed")
        row.update(terminal_reason=reply.get("terminalReason"), turns=reply.get("num_turns"),
                   usage=reply.get("usage"), resumed=bool(resume))
    require(any(x.get("finish") == "tool_calls" for x in row["requests"]) == (not resume), "unexpected_tools")
    return sid


def interactive(client, env, work, row):
    import fcntl
    import termios
    size = (40, 146)
    with metered(work.parent, env, row, COMBINE) as (profile, meter):
        profile.update(TERM="xterm-256color", COLORTERM="truecolor")
        master, slave = os.openpty()
        try:
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", *size, 0, 0))
            proc = subprocess.Popen([client, "--no-alt-screen", "--model", kimi.SELECTED, COMBINE],
                                    stdin=slave, stdout=slave, stderr=slave, env=profile, cwd=work,
                                    start_new_session=True)
        except BaseException:
            os.close(master)
            raise
        finally:
            os.close(slave)
        screen = bytearray()

        def pump(seconds):
            limit = time.monotonic() + seconds
            while time.monotonic() < limit and proc.poll() is None:
                require(len(screen) < 16 * 1024 * 1024, "pty_limit")
                if not select.select([master], [], [], min(.1, max(0., limit-time.monotonic())))[0]:
                    continue
                try:
                    data = os.read(master, 65536)
                except OSError:
                    break
                if not data:
                    break
                screen.extend(data)
                for query, answer in ((b"\x1b[6n", b"\x1b[1;1R"), (b"\x1b[c", b"\x1b[?1;2c")):
                    if query in data:
                        os.write(master, answer)

        start = now()
        try:
            while ms(start) < 120000 and proc.poll() is None:
                pump(.12)
                with meter.lock:
                    done = any(x.get("stream") and x.get("finish") == "stop" for x in meter.rows)
                if done and b"fern-3047" in re.sub(rb"\x1b\[[0-9;:?]*[a-zA-Z]", b"", screen):
                    row["visible_ms"] = ms(start)
                    break
            require("visible_ms" in row, "no_visible_answer")
            # Follow the shipped TUI's idle exit sequence, never /quit a live turn.
            # Give the optional background suggestion up to 12 s to finish.
            # A missing suggestion remains visible in the request receipts.
            until = time.monotonic() + 12
            while time.monotonic() < until and proc.poll() is None:
                pump(.25)
                with meter.lock:
                    auxiliary = [x for x in meter.rows if not x.get("stream")]
                    ready = auxiliary and all("model_ms" in x for x in auxiliary)
                if ready and ms(start) - row["visible_ms"] > 1500:
                    break
            for key, duration in [(b"\x15", .08), (b"\x03", .20), (b"\x03", 8)]:
                if proc.poll() is None:
                    os.write(master, key)
                    pump(duration)
            require(proc.wait(timeout=5) == 0, "terminal_exit")
        finally:
            stop_client(proc)
            os.close(master)
            row.update(exit=proc.returncode, terminal_bytes=len(screen), columns=size[1], lines=size[0])
    require(any(x.get("finish") == "tool_calls" for x in row["requests"]), "missing_read_call")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--live", action="store_true", required=True)
    parser.add_argument("--arm", nargs=2, action="append", required=True, metavar=("ID", "CLIENT"))
    parser.add_argument("--out", type=Path, required=True)
    paths = ["headless", "structured", "exchange"] + (["terminal"] if os.name == "posix" else [])
    parser.add_argument("--paths", nargs="+", choices=paths, default=paths)
    args = parser.parse_args()
    clients = {label: Path(binary).resolve(strict=True) for label, binary in args.arm}
    if "exchange" in args.paths and set(clients) != {"A", "B"}:
        parser.error("Exchanging the installed pair requires A and B")
    args.out.mkdir(parents=True)
    builds = {key: identity(client) for key, client in clients.items()}
    if len({r["acp_sha256"] for r in builds.values()}) != len(builds):
        parser.error("Each candidate must use a distinct agent")
    report = dict(model=kimi.spec(), builds=builds, rows=[], release_eligible=False)
    failed = False
    for path in args.paths:
        for arm in clients:
            with tempfile.TemporaryDirectory(prefix="aster-live-pair-") as name:
                work, env = kimi.isolated(Path(name).resolve())
                fixture = work / "sample.txt"
                fixture.write_text("project_code=sapphire-7317\nzone=fern\nbatch=3047\n")
                sid = None
                direction = arm + ({"A": "B", "B": "A"}[arm] if path == "exchange" else "")
                for side in direction:
                    row = dict(path=path, direction=direction, arm=side, utc=utc(), ok=False)
                    report["rows"].append(row)
                    try:
                        if path == "terminal":
                            interactive(clients[side], env, work, row)
                        else:
                            sid = headless(clients[side], env, work, row, sid)
                        if fixture.exists():
                            require(fixture.read_text() == "project_code=sapphire-7317\nzone=fern\nbatch=3047\n", "mutation")
                            fixture.unlink()
                        row["ok"] = True
                    except Exception as error:
                        code = str(error)
                        row["failure"] = code if type(error) is ValueError and code.isidentifier() else type(error).__name__
                        failed = True
                    print(path, direction, side, row["ok"], row.get("failure", ""), row.get("elapsed_ms"), flush=True)
                    dump(args.out / "report.json", report)
                    if not row["ok"]:
                        break
    require(builds == {key: identity(client) for key, client in clients.items()}, "client_changed")
    if failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
