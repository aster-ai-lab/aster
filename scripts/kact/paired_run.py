"""Isolated, paired Aster ACP trials. Only synthetic tasks through the nominated Kimi model."""
import argparse
from collections import Counter
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import platform
import queue
import random
import signal
import subprocess
import tempfile
import threading
import time

from candidate import dump, output
from replay import final_usage
from paired_tasks import tasks, fingerprint, grade
from toolchain import sha
import kimi


def now():
    return time.monotonic_ns()


def ms(start, end=None):
    return round(((now() if end is None else end) - start) / 1e6, 3)


def utc():
    return dt.datetime.now(dt.timezone.utc).isoformat()


def fixture(root, task, server):
    work, env = kimi.isolated(root)
    if server is not None:
        # Upstream credentials stay in the meter. The tested binary gets
        # exactly one selectable provider and only a per-run loopback key.
        env["ASTER_CONFIG"] = str(server.overlay(root))
    for name, text in task["files"].items():
        dest = work / name
        if not dest.resolve().is_relative_to(work):
            raise ValueError("Fixture escaped temporary workspace")
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_text(text, encoding="utf-8")
    return (work, env)


def read_lines(pipe, inbox):
    while True:
        line = pipe.readline(64 * 1024 * 1024 + 1)
        inbox.put((now(), line))
        if not line or len(line) > 64 * 1024 * 1024:
            return


def finish(proc, row, timeout):
    """Reap this PID once. ru_maxrss is bytes on Darwin, KiB on Linux."""
    start = now()
    try:
        proc.stdin.close()
    except BrokenPipeError:
        pass
    if os.name == "posix":
        while True:
            pid, code, usage = os.wait4(proc.pid, os.WNOHANG)
            if pid:
                break
            if ms(start) > timeout * 1000:
                row["shutdown_timeout"] = True
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                _, code, usage = os.wait4(proc.pid, 0)
                break
            time.sleep(.002)
        proc.returncode = os.waitstatus_to_exitcode(code)
        row.update(peak_rss_bytes=usage.ru_maxrss * (1 if platform.system() == "Darwin" else 1024),
                   cpu_user_ms=round(1000 * usage.ru_utime, 3), cpu_system_ms=round(1000 * usage.ru_stime, 3),
                   cpu_ms=round(1000 * (usage.ru_utime + usage.ru_stime), 3),
                   block_inputs=usage.ru_inblock, block_outputs=usage.ru_oublock,
                   voluntary_switches=usage.ru_nvcsw, involuntary_switches=usage.ru_nivcsw)
    else:
        try:
            proc.wait(timeout)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
            row["shutdown_timeout"] = True
    row.update(shutdown_ms=ms(start), exit=proc.returncode)


class Wire:
    def __init__(self, proc, row, timeout):
        self.proc, self.row, self.timeout = proc, row, timeout
        self.inbox = queue.Queue()
        self.reader = threading.Thread(target=read_lines, args=(proc.stdout, self.inbox), daemon=True)
        self.reader.start()
        self.session = None
        self.request = 0
        self.prompt_start = 0
        self.calls = {}
        self.events = Counter()
        self.text = []
        self.row.update(input_bytes=0, output_bytes=0, approvals=0, denied=0, tools=[], read_ok=False)

    def send(self, obj):
        raw = (json.dumps(dict(jsonrpc="2.0", **obj), ensure_ascii=False) + "\n").encode()
        self.row["input_bytes"] += len(raw)
        self.proc.stdin.write(raw)
        self.proc.stdin.flush()

    def process(self, event, when):
        method = event.get("method", "")
        params = event.get("params") or {}
        if params.get("sessionId") not in (None, self.session):
            raise ValueError("Notification session mismatch")
        if "id" in event:
            if method == "session/request_permission":
                self.row["approvals"] += 1
                self.row["denied"] += 1
                self.send(dict(id=event["id"], result={"outcome": {"outcome": "cancelled"}}))
            else:
                self.send(dict(id=event["id"], error={"code": -32601, "message": "Method not supported"}))
        update = params.get("update") or {}
        kind = update.get("sessionUpdate") or method
        self.events[kind] += 1
        if kind == "agent_message_chunk":
            text = update.get("content", {}).get("text", "")
            if text:
                if self.prompt_start:
                    self.row.setdefault("ttft_ms", ms(self.prompt_start, when))
                self.text.append(text)
        if kind == "tool_call":
            name = str(update.get("title", ""))
            item = dict(name=name, status=update.get("status"), kind=update.get("kind"))
            self.calls[update["toolCallId"]] = item
            self.row["tools"].append(item)
        if kind == "tool_call_update":
            tool = self.calls.get(update["toolCallId"])
            if tool is not None and update.get("status"):
                tool["status"] = update["status"]
                if tool["status"] == "completed" and (tool["kind"] == "read" or tool["name"].lower().startswith("read")):
                    self.row["read_ok"] = True

    def call(self, method, params):
        self.request += 1
        # A notification handler can make a nested query while this call
        # is in flight. Its new request number must not replace ours.
        request = self.request
        started = now()
        if method == "session/prompt":
            self.prompt_start = started
        self.send(dict(id=request, method=method, params=params))
        for _ in range(4096):
            remaining = self.timeout - (now() - started) / 1e9
            if remaining <= 0:
                raise TimeoutError(method)
            try:
                when, line = self.inbox.get(timeout=remaining)
            except queue.Empty:
                raise TimeoutError(method) from None
            if not line or len(line) > 64 * 1024 * 1024:
                raise RuntimeError(f"Unexpected EOF or oversized frame in {method}")
            self.row["output_bytes"] += len(line)
            event = json.loads(line)
            if event.get("jsonrpc") != "2.0":
                raise RuntimeError("Invalid JSON-RPC envelope")
            if "method" not in event:
                if event.get("id") != request:
                    raise RuntimeError("Client correlation failure")
                if event.get("error") is not None:
                    self.last_error = event["error"]
                    self.row["rpc_error"] = event["error"].get("code")
                    raise RuntimeError(f"Error reply on {method}")
                return event["result"], when
            self.process(event, when)
        raise RuntimeError("Excessive notifications")


def exchange(proc, row, started, task, work, timeout):
    wire = Wire(proc, row, timeout)
    try:
        init, t0 = wire.call("initialize", dict(protocolVersion=1, clientCapabilities={}))
        row["initialize_ms"] = ms(started, t0)
        if init["_meta"]["modelState"]["currentModelId"] != kimi.SELECTED:
            raise RuntimeError("Initialization model mismatch")
        if init["protocolVersion"] != 1 or init["_meta"]["asterCode"] is not True:
            raise RuntimeError("Invalid agent identity")
        opened, t1 = wire.call("session/new", dict(cwd=str(work), mcpServers=[], _meta={"aster/modelId": kimi.SELECTED}))
        row["selected_model"] = opened["models"]["currentModelId"]
        if row["selected_model"] != kimi.SELECTED:
            raise RuntimeError("Session model mismatch")
        wire.session = opened["sessionId"]
        row["open_ms"] = ms(t0, t1)
        row["ready_ms"] = ms(started, t1)
        response, t2 = wire.call("session/prompt", dict(sessionId=wire.session,
                                 prompt=[dict(type="text", text=task["prompt"])],
                                 _meta={"promptId": task["id"]}))
        meta = response.get("_meta", {})
        row["prompt_ms"] = ms(wire.prompt_start, t2)
        row["e2e_ms"] = ms(started, t2)
        row["stop"] = response["stopReason"]
        row["usage"] = meta.get("usage")
        row["correlated"] = meta.get("promptId") == task["id"]
    finally:
        row["events"] = dict(wire.events)
        row["answer"] = "".join(wire.text).replace(str(work.parent), "<FIXTURE>")
        row["answer_bytes"] = len(row["answer"].encode())
        finish(proc, row, min(45, timeout))
        wire.reader.join(timeout=5)
        row.update(extra_frames=0, trailing_usage=[])
        eof = False
        while not wire.inbox.empty():
            _, raw = wire.inbox.get_nowait()
            if raw == b"":
                eof = True
                break
            row["output_bytes"] += len(raw)
            try:
                tokens = final_usage(raw, wire.session)
                if row["trailing_usage"] and tokens <= row["trailing_usage"][-1]:
                    raise ValueError("Regressing final usage")
                row["trailing_usage"].append(tokens)
            except ValueError:
                row["extra_frames"] += 1
        if not eof or wire.reader.is_alive() or not wire.inbox.empty():
            row["extra_frames"] += 1
        proc.stdout.close()


def run(arm, binary, task, repeat, order, seed, server, root, timeout):
    row = dict(task=task["id"], category=task["category"], arm=arm, repeat=repeat, order=order,
               pair_key=seed, utc=utc(), completed=False, passed=False, correct=False)
    work, env = fixture(root, task, server)
    server.start(task)
    try:
        with (root / "err").open("wb") as log:
            started = now()
            try:
                proc = subprocess.Popen([binary, "--cwd", work, "--model", kimi.SELECTED], env=env, cwd=work, stdin=-1,
                                        stdout=-1, stderr=log, start_new_session=True)
                exchange(proc, row, started, task, work, timeout)
            except (ValueError, OSError, RuntimeError, KeyError, TypeError) as error:
                # No raw server details, local paths or request data in evidence.
                row["failure"] = type(error).__name__
            row["wall_ms"] = ms(started)
    finally:
        provider = server.stop()
    row["usage_complete"] = bool(provider) and all(r.get("status") == 200 and "input_tokens" in r and "output_tokens" in r for r in provider)
    row["cache_reported"] = bool(provider) and all("cached_tokens" in r for r in provider)
    row.update(requests=provider, attempts=len(provider), stderr_bytes=(root / "err").stat().st_size,
               input_tokens=sum(r.get("input_tokens", 0) for r in provider),
               output_tokens=sum(r.get("output_tokens", 0) for r in provider),
               cache_tokens=sum(r.get("cached_tokens", 0) for r in provider),
               auxiliary=sum(not r.get("stream") for r in provider))
    row["tokens"] = row["input_tokens"] + row["output_tokens"]
    if row["usage_complete"] and any(n > row["tokens"] for n in row.get("trailing_usage", [])):
        row["failure"] = "Unexplained final usage"
    row["provider_ok"] = (any(r.get("stream") and r.get("has_prompt") for r in provider)
                          and all(not r.get("error") and r.get("finish") and r.get("model") == kimi.MODEL for r in provider))
    row["completed"] = bool(not row.get("failure") and row.get("exit") == 0 and row["provider_ok"]
                            and row.get("correlated") and row.get("extra_frames") == 0
                            and row.get("stop") == "end_turn" and row.get("answer", "").strip())
    row.update(grade(task, row.get("answer", ""), row.get("read_ok", False)))
    row["passed"] = row["completed"] and row["correct"]
    return row


def matrix(selected, repeats, seed):
    """Block on task and repeat. Balance which arm runs first across the run."""
    schedule = [(task, repeat) for repeat in range(1, repeats + 1) for task in selected]
    rng = random.Random(seed)
    rng.shuffle(schedule)
    order = [i % 2 == 0 for i in range(len(schedule))]
    rng.shuffle(order)
    for (t, r), first in zip(schedule, order, strict=True):
        key = int.from_bytes(hashlib.sha256(f'{seed}/{t["id"]}/{r}'.encode()).digest()[:4], "big")
        yield t, r, ("AB" if first else "BA"), key % 900_000_000


def main():
    import shutil
    parser = argparse.ArgumentParser()
    parser.add_argument("--baseline", type=Path, required=True)
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--live", action="store_true", required=True, help="Send the selected synthetic tasks to the user-approved Kimi connection")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--repeat", type=int, default=3)
    parser.add_argument("--seed", type=int, default=20261222)
    parser.add_argument("--timeout", type=int, default=180)
    parser.add_argument("--tasks", help="Comma-separated task IDs for smoke runs only")
    parser.add_argument("--resume", action="store_true", help="Keep every complete row, including failures")
    args = parser.parse_args()
    if not 1 <= args.repeat <= 10 or args.timeout <= 0:
        parser.error("Invalid trial limits")
    arms = {"A": args.baseline.resolve(strict=True), "B": args.candidate.resolve(strict=True)}
    identities = {k: dict(binary_sha256=sha(v), build=output(v, "--build-id")) for k, v in arms.items()}
    if identities["A"]["binary_sha256"] == identities["B"]["binary_sha256"]:
        parser.error("A and B require different executables")
    selected = tasks()
    if args.tasks:
        wanted = set(args.tasks.split(","))
        selected = [t for t in selected if t["id"] in wanted]
        if not selected or len(selected) != len(wanted):
            parser.error("Invalid task selection")
    model = kimi.spec()
    out = args.out.resolve()
    out.mkdir(mode=0o700, exist_ok=args.resume, parents=True)
    spec = dict(schema="aster.k.paired-model.v1", arms=identities, model=model, seed=args.seed,
                timeout=args.timeout, repeats=args.repeat, dataset=fingerprint(), selected=[t["id"] for t in selected],
                runner={file: sha(Path(__file__).with_name(file)) for file in
                        ("paired_run.py", "paired_tasks.py", "kimi.py")},
                platform=platform.platform(), expected_rows=len(selected) * args.repeat * 2,
                paired_full=(len(selected) == 200 and args.repeat >= 3), release_eligible=False)
    manifest = out / "manifest.json"
    raw = out / "trials.jsonl"
    seen = set()
    if args.resume:
        if (out / "sealed.json").exists():
            raise ValueError("The run is already sealed")
        if json.loads(manifest.read_text()) != spec:
            raise ValueError("Cannot mix trials with different inputs")
        if json.loads((out / "tasks.json").read_text()) != selected:
            raise ValueError("Cannot resume a changed task list")
        plan = [(task["id"], repeat, arm, seed, position)
                for task, repeat, order, seed in matrix(selected, args.repeat, args.seed)
                for position, arm in enumerate(order)]
        for line in raw.read_text().splitlines():
            row = json.loads(line)
            key = (row["task"], row["repeat"], row["arm"])
            if key in seen or len(seen) >= len(plan) or (*key, row["pair_key"], row["order"]) != plan[len(seen)]:
                raise ValueError("Earlier trials do not match the allocated prefix")
            seen.add(key)
    else:
        dump(manifest, spec)
        dump(out / "tasks.json", selected)
    with tempfile.TemporaryDirectory(prefix="aster-ab-") as tmp, raw.open("a", encoding="utf-8") as rows:
        root = Path(tmp).resolve() / "case"
        for task, r, order, seed in matrix(selected, args.repeat, args.seed):
            for position, arm in enumerate(order):
                key = task["id"], r, arm
                if key in seen:
                    continue
                root.mkdir(mode=0o700)
                try:
                    if kimi.spec() != model:
                        raise ValueError("Model settings changed")
                    with kimi.Meter() as server:
                        row = run(arm, arms[arm], task, r, position, seed, server, root, args.timeout)
                    rows.write(json.dumps(row, ensure_ascii=False, allow_nan=False, separators=(",", ":")) + "\n")
                    rows.flush()
                    os.fsync(rows.fileno())
                    seen.add(key)
                    print(len(seen), *key, row["completed"], row["passed"], row["wall_ms"],
                          row.get("stop", row.get("failure")), row["tokens"], flush=True)
                    if any(r.get("status") in (401, 402, 403) for r in row["requests"]):
                        raise RuntimeError("Authorization or quota failure. See the retained attempt.")
                finally:
                    shutil.rmtree(root)
    if (len(seen) != spec["expected_rows"] or any(sha(v) != identities[a]["binary_sha256"] for a, v in arms.items())
            or any(sha(Path(__file__).with_name(k)) != v for k, v in spec["runner"].items())
            or json.loads(manifest.read_text()) != spec or json.loads((out / "tasks.json").read_text()) != selected):
        raise ValueError("Incomplete run or changed binary")
    dump(out / "sealed.json", dict(manifest=sha(manifest), trials=sha(raw), tasks=sha(out / "tasks.json"),
                                   count=len(seen), finished=utc()))


if __name__ == "__main__":
    main()
