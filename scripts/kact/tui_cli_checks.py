"""Compare two installed CLI pairs against the identical loopback model.

Plain output and stderr are byte contracts. Structured JSON preserves types,
fields, arrays, and event order, ignoring object key order and indentation.
Validate one canonical v4 session UUID and distinct event UUIDs before mapping
them by position. Only elapsed duration_ms and this trial's actual workspace
are variable. Model request hashes cover the entire JSON body, replacing the
exact workspace only in system content. No agent override or live credentials.
"""
import argparse
import hashlib
from http.server import ThreadingHTTPServer
import json
from pathlib import Path
import subprocess
import tempfile
import threading
import uuid

from candidate import dump
from live_cli import identity, require
import replay
from toolchain import EXE, sha
from tui_frames import difference


TEXT_BLOCKS = [{"type": "text", "text": replay.QUESTION}]
FAILURES = {
    "empty-single": (1, ["-p", " "]),
    "empty-blocks": (1, ["--prompt-json", "[]"]),
    "invalid-output": (2, ["--output-format", "yaml"]),
    "duplicate-single": (2, ["-p", "a", "--print", "b"]),
    "duplicate-output": (2, ["--output-format", "plain", "--output-format", "json"]),
    "duplicate-version": (2, ["-V", "--version"]),
    "conflicting-mode": (2, ["--minimal", "--fullscreen"]),
    "conflicting-session": (2, ["--continue", "--resume", "id"]),
    "conflicting-source": (2, ["-p", "a", "--prompt-json", "[]"]),
    "missing-title": (1, ["--resume", "missing title", "-p", "must not reach the provider"]),
    **{f"missing-{option}": (2, [f"--{option}"]) for option in
       ("model", "output-format", "single", "prompt-file", "prompt-json", "load", "cwd", "effort")},
}
CASES = {
    "short-version": ["-v"], "upper-version": ["-V"], "long-version": ["--version"],
    "version": ["version"], "v": ["v"], "version-json": ["version", "--json"],
    "non-tty": [], "non-tty-model": ["--model", "second/alternate"],
    "direct-mode": ["--no-auto-update", "--no-leader"],
    "printed": ["--print", replay.QUESTION, "--no-auto-update"],
    "single": ["-p", replay.QUESTION],
    "plain": ["--single", replay.QUESTION, "--output-format", "plain"],
    "prompt-json": ["--prompt-json", json.dumps(TEXT_BLOCKS, ensure_ascii=False)],
    "prompt-wrapped": ["--prompt-json", json.dumps(dict(type="acp", content=TEXT_BLOCKS), ensure_ascii=False)],
    "prompt-file": ["--prompt-file", "输入 文件.txt"],
    "prompt-file-json": ["--prompt-file", "输入 文件.json"],
    **{fmt: ["-p", replay.QUESTION, "--output-format", fmt]
       for fmt in ("json", "streaming-json", "streaming-messages-json")},
    "model-cwd": ["--model", "second/alternate", "-p", replay.QUESTION,
                  "--output-format", "streaming-messages-json", "--cwd"],
    **{name: argv for name, (_, argv) in FAILURES.items()},
}
ANSWER = "".join(replay.CHUNKS)


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, ensure_ascii=False, allow_nan=False).encode()).hexdigest()


def unique(items):
    require(len(dict(items)) == len(items), "duplicate JSON property")
    return dict(items)


def read_uuid(value):
    require(isinstance(value, str), "invalid UUID type")
    parsed = uuid.UUID(value)
    require(parsed.version == 4 and str(parsed) == value, "expected canonical v4 UUID")
    return value


def project(case, raw, workspace):
    text = raw.decode("utf-8")
    require(text.endswith("\n"), "missing final LF")
    if case in ("single", "plain", "printed") or case.startswith("prompt-"):
        require(text == ANSWER + "\n", "plain text mismatch")
        return text
    if case == "version-json":
        version = json.loads(text, object_pairs_hook=unique)
        require(version["product"] == "Aster" and version["currentVersion"], "missing version")
        return version
    if case not in ("json", "streaming-json", "streaming-messages-json", "model-cwd"):
        return text
    if case == "json":
        events = [json.loads(text, object_pairs_hook=unique)]
        require(events[0]["text"] == ANSWER, "JSON text mismatch")
    else:
        events = [json.loads(line, object_pairs_hook=unique) for line in text[:-1].split("\n")]
    result = events[-1]
    require(isinstance(result["usage"], dict) and result["usage"] and result["outcome"] == "completed",
            "missing usage or completion")
    if case in ("json", "streaming-json"):
        read_uuid(result["sessionId"])
        result["sessionId"] = "<session>"
        require(result["stopReason"] == "end_turn", "bad stop reason")
        if case == "streaming-json":
            require(result["type"] == "end" and [e["data"] for e in events if e["type"] == "text"] == replay.CHUNKS,
                    "streaming text or end mismatch")
        return events
    require([e["type"] for e in events] == ["system", "assistant", "result"], "unexpected message order")
    require(events[0]["cwd"] == str(workspace), "wrong working directory")
    events[0]["cwd"] = "<workspace>"
    require(result["result"] == ANSWER and result["stop_reason"] == "end_turn"
            and events[1]["message"]["content"] == [{"type": "text", "text": ANSWER}], "message content mismatch")
    require(type(result["duration_ms"]) is int and result["duration_ms"] >= 0, "bad elapsed time")
    result["duration_ms"] = "<elapsed>"
    sid = read_uuid(result["session_id"])
    seen = {sid}
    for index, event in enumerate(events):
        require(event["session_id"] == sid and read_uuid(event["uuid"]) not in seen, "inconsistent ids")
        seen.add(event["uuid"])
        event.update(uuid=f"<event:{index}>", session_id="<session>")
    return events


def requests(case, records, workspace):
    if replay.QUESTION not in CASES[case] and not case.startswith("prompt-"):
        require(not records, "unexpected model request")
        return []
    selected = "alternate" if case == "model-cwd" else "gpt"
    require(all(r.get("model") == selected for r in records), "wrong provider model")
    streams = [r for r in records if r.get("stream") is True]
    require(len(streams) == 1, "expected one prompt request")
    messages = streams[0]["messages"]
    require(messages[-1] == {"role": "user", "content": replay.QUESTION}, "user prompt changed")
    require(messages[0]["role"] == "system" and str(workspace) in messages[0]["content"], "wrong prompt workspace")
    messages[0]["content"] = messages[0]["content"].replace(str(workspace), "<workspace>")
    return [dict(stream=r["stream"], sha256=digest(r)) for r in records]


def measure(client, case):
    with tempfile.TemporaryDirectory(prefix="aster CLI 测试 ") as tmp, \
            ThreadingHTTPServer(("127.0.0.1", 0), replay.Model) as model:
        root = Path(tmp).resolve()
        workspace = root
        args = CASES[case]
        env = replay.test_environment(root, model.server_port)
        if case.startswith("prompt-file"):
            content = (json.dumps(TEXT_BLOCKS, ensure_ascii=False)
                       if case == "prompt-file-json" else f"  {replay.QUESTION}\n")
            (root / args[1]).write_text(content, encoding="utf-8", newline="\n")
        if case == "model-cwd":
            workspace = root / "工作 目录"
            workspace.mkdir()
            args = [*args, str(workspace)]
            with Path(env["ASTER_CONFIG"]).open("a", encoding="utf-8", newline="\n") as acl:
                acl.write('providers "second" { base_url = "http://127.0.0.1:%d/v1" api_key = "test" '
                          'models "alternate" {} }\n' % model.server_port)
        model.requests = []
        threading.Thread(target=model.serve_forever, args=(0.02,), daemon=True).start()
        try:
            run = subprocess.run([client, *args], cwd=root, env=env, stdin=subprocess.DEVNULL,
                                 capture_output=True, timeout=45)
        finally:
            model.shutdown()
        row = dict(exit=run.returncode, stderr_sha256=hashlib.sha256(run.stderr).hexdigest(),
                   stdout_sha256=hashlib.sha256(run.stdout).hexdigest(), request_count=len(model.requests))
        try:
            if case in FAILURES:
                require(run.returncode == FAILURES[case][0] and run.stderr and not run.stdout and not model.requests,
                        "expected rejection before invoking the model")
                row.update(requests=[], output="")
                return row
            require(run.returncode == 0 and not run.stderr, "unexpected exit or stderr")
            row["requests"] = requests(case, model.requests, workspace)
            row["output"] = project(case, run.stdout, workspace)
        except (KeyError, ValueError, TypeError, IndexError) as error:
            row["error"] = str(error)
        return row


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for field in ("baseline", "candidate", "out"):
        parser.add_argument("--" + field, type=Path, required=True)
    args = parser.parse_args()
    clients = {arm: (folder / ("aster" + EXE)).resolve(strict=True)
               for arm, folder in (("A", args.baseline), ("B", args.candidate))}
    inputs = {arm: identity(client) for arm, client in clients.items()}
    args.out.mkdir(parents=True, mode=0o700)
    dump(args.out / "manifest.json", dict(schema="aster.k.tui-cli.v1", arms=inputs, cases=CASES,
         script=sha(Path(__file__)), fixture=sha(Path(replay.__file__)), comparison=__doc__, release_eligible=False))
    failed = []
    with (args.out / "trials.jsonl").open("x", encoding="utf-8", newline="\n") as log:
        for case in CASES:
            row = {}
            for arm, client in clients.items():
                try:
                    row[arm] = measure(client, case)
                except subprocess.TimeoutExpired:
                    row[arm] = dict(error="timeout")
            a, b = row["A"], row["B"]
            differences = [field for field in ("exit", "stderr_sha256", "requests", "output")
                           if digest(a.get(field)) != digest(b.get(field))]
            if "output" in differences:
                row["first_difference"] = difference(a.get("output"), b.get("output"))
            if differences or "error" in a or "error" in b:
                failed.append(case)
            row.update(case=case, differences=differences, equal=case not in failed)
            print(case, "ok" if row["equal"] else (differences, a.get("error"), b.get("error")), flush=True)
            log.write(json.dumps(row, ensure_ascii=False, allow_nan=False) + "\n")
            log.flush()
    require(inputs == {arm: identity(client) for arm, client in clients.items()}, "CLI pair changed during test")
    dump(args.out / "report.json", dict(manifest=sha(args.out / "manifest.json"),
         trials=sha(args.out / "trials.jsonl"), total=len(CASES), passed=len(CASES) - len(failed), failed=failed,
         same_pair=inputs["A"] == inputs["B"], release_eligible=False))
    if failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
