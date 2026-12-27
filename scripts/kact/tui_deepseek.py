"""Replay the original bound-goal PTY and ACP test with a local DeepSeek fixture."""
import argparse
import hashlib
from http.server import ThreadingHTTPServer
import json
from pathlib import Path
import re
import subprocess
import tempfile
import threading
import time

from candidate import dump
import contracts
from live_cli import identity, require, stop_client
import replay
from toolchain import EXE, ROOT, sha
from tui_e2e import TIMEOUT

SUITE = "shipped_tui_e2e"
TEST = "shipped_bound_goal_real_llm"
MODEL = "deepseek-flash"
ORACLES = ["pager-seed", "stdio-policy-goal-review", "stdio-bind-status-pause",
           "pager-reopen-status", "pager-resume-completes", "reopen-completed", "stdio-clear"]
STEPS = ["seed", "policy", "read", "write", "bash", "verified", "evaluation"]
SEED = "Reply with the word SEED, a hyphen, then the number "
POLICY = "Reply with the word ADMITTED and nothing else. Do not use tools."
STEP = "Write the exact release code from release.txt (the code only) to a new file report.txt"


def tool(step, name, **args):
    return dict(tool_calls=[dict(id="call_" + step, type="function",
                                 function=dict(name=name, arguments=json.dumps(args)))])


def reply(request, steps):
    require(request["model"] == MODEL, "model")
    if request.get("stream") is False:
        return "metadata", dict(content="[]")
    require(request.get("stream") is True and steps == STEPS[:len(steps)]
            and len(steps) < len(STEPS), "unexpected turn")
    messages = request["messages"]
    names = {item["function"]["name"] for item in request.get("tools", [])}
    if not names:
        require(steps == STEPS[:-1] and any(m["role"] == "system" and
                "You are an evaluation assistant. Given a goal" in m["content"] for m in messages),
                "unexpected evaluation")
        return "evaluation", dict(content=json.dumps(dict(achieved=True, progress=1.0, remaining_criteria=[])))
    last = messages[-1]
    text = last["content"]
    if not steps:
        number = text.partition(SEED)[2].partition(", and nothing else. Do not use tools.")[0]
        require(last["role"] == "user" and len(number) == 4 and number.isdecimal(), "seed")
        return "seed", dict(content="SEED-" + number)
    if steps == ["seed"]:
        require(last["role"] == "user" and POLICY in text, "policy")
        return "policy", dict(content="ADMITTED")
    if steps == STEPS[:2]:
        require(STEP in text and "read" in names, "admitted step")
        return "read", tool("read", "read", file_path="release.txt")
    require(steps[-1] in {"read", "write", "bash"}, "unexpected tool")
    require(last["role"] == "tool" and messages[-2]["role"] == "assistant", "tool output")
    call, = messages[-2]["tool_calls"]
    expected = "bash" if steps[-1] == "write" else steps[-1]
    require(call["id"] == last["tool_call_id"] and call["function"]["name"] == expected, "tool order")
    if steps[-1] == "read":
        codes = re.findall(r"release code: (RC-[0-9a-f]{32})\b", text)
        require(len(codes) == 1 and "bash" in names, "release code")
        return "write", tool("write", "bash", command=f"printf '%s' '{codes[0]}' > report.txt",
                             sandbox_permissions="require_escalated", justification="Write the release report")
    require(text.strip() == "Tool exit code: 0", "unsuccessful shell tool")
    if steps[-1] == "write":
        require("bash" in names, "verification command")
        return "bash", tool("check", "bash", command="test -f report.txt", sandbox_permissions="require_escalated",
                            justification="Verify the generated report")
    return "verified", dict(content="Verified report.txt.")


class GoalModel(replay.Model):
    def do_POST(self):
        server = self.server
        try:
            size = int(self.headers["Content-Length"])
            require(self.path == "/v1/chat/completions" and 0 < size <= replay.MAX_BYTES, "request")
            raw = self.rfile.read(size)
            request = json.loads(raw)
            with server.lock:
                phase, message = reply(request, server.steps)
                if phase in STEPS:
                    server.steps.append(phase)
                server.record(dict(phase=phase, model=request["model"], request=hashlib.sha256(raw).hexdigest()))
        except (ValueError, KeyError, TypeError, IndexError, AttributeError) as exc:
            server.record(dict(error=str(exc) if isinstance(exc, ValueError) else type(exc).__name__))
            return self.send_error(400)
        if phase == "bash":
            # The original driver samples the dialog every 500 ms. Let it
            # observe dismissal before offering the separate verification.
            time.sleep(1)
        finish = "tool_calls" if "tool_calls" in message else "stop"
        usage = dict(prompt_tokens=64, completion_tokens=16, total_tokens=80)
        if request.get("stream"):
            for index, call in enumerate(message.get("tool_calls", [])):
                call["index"] = index
            events = [dict(choices=[dict(index=0, delta=message)]),
                      dict(choices=[dict(index=0, delta={}, finish_reason=finish)]), dict(choices=[], usage=usage)]
            body = "".join("data: " + json.dumps(event) + "\n\n" for event in events) + "data: [DONE]\n\n"
            content_type = "text/event-stream"
        else:
            body = json.dumps(dict(id="recorded", object="chat.completion", usage=usage, choices=[
                dict(index=0, finish_reason=finish, message=dict(role="assistant", **message))]))
            content_type = "application/json"
        data = body.encode()
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def run(pair, test, directory):
    client = pair / ("aster" + EXE)
    with tempfile.TemporaryDirectory() as fresh, ThreadingHTTPServer(("127.0.0.1", 0), GoalModel) as server:
        home = Path(fresh)
        env = replay.test_environment(home, server.server_port)
        acl = Path(env.pop("ASTER_CONFIG"))
        origin = f"http://127.0.0.1:{server.server_port}"
        acl.write_text(f'default_model = "deepseek/{MODEL}"\nproviders "deepseek" {{\n'
                       f'  base_url = "{origin}/v1"\n  api_key = "test"\n  models "{MODEL}" {{}}\n}}\n',
                       encoding="utf-8")
        env.update(ASTER_CONFIG_FILE=str(acl), ASTER_ACP_BIN=str(pair / ("aster-acp" + EXE)),
                   ASTER_TUI_BIN=str(client), ASTER_DISABLE_CODEX_ACCOUNT="1",
                   HTTP_PROXY=origin, HTTPS_PROXY=origin, NO_PROXY="127.0.0.1")
        server.lock = threading.Lock()
        server.steps = []
        with (directory / "calls.jsonl").open("x", encoding="utf-8") as calls, \
                (directory / "test.log").open("xb") as out, (directory / "test.stderr").open("xb") as err:
            server.record = lambda row: print(json.dumps(row), file=calls, flush=True)
            threading.Thread(target=server.serve_forever, daemon=True).start()
            try:
                proc = subprocess.Popen([test, "--ignored", "--exact", TEST, "--nocapture", "--test-threads=1",
                                         "--color=never"], cwd=contracts.ACP, env=env, start_new_session=True,
                                        stdin=subprocess.DEVNULL, stdout=out, stderr=err)
                try:
                    return proc.wait(timeout=TIMEOUT)
                except subprocess.TimeoutExpired:
                    stop_client(proc)
                    return 124
            finally:
                server.shutdown()


def manifest(arms, anchor):
    require(set(arms) == {"A", "B"} and arms["A"] != arms["B"], "Expected distinct pairs")
    files = contracts.suite_sources(SUITE)
    for path in (Path(__file__), Path(replay.__file__), Path(contracts.__file__), ROOT / "Cargo.lock",
                 contracts.ACP / "Cargo.toml", ROOT / "apps/aster/tests/support/python.rs",
                 ROOT / "apps/aster/tests/tui_913_real_llm/acp_trace_proxy.py"):
        files[path.relative_to(ROOT).as_posix()] = sha(path)
    return dict(arms=arms, anchor=sha(anchor), files=files, timeout=TIMEOUT, test=TEST, release_eligible=False)


def observation(directory):
    status = json.loads((directory / "status.json").read_bytes())
    test = contracts.observation(directory / "test.log", status["returncode"], status["seconds"])
    stderr = directory / "test.stderr"
    body = stderr.read_text(encoding="utf-8", errors="replace")
    checks = re.findall(rf"^ORACLE test={TEST} name=(\S+) result=pass detail=.+$", body, re.M)
    path = directory / "calls.jsonl"
    calls = [json.loads(line) for line in path.read_bytes().splitlines()]
    require(all(isinstance(row, dict) for row in calls), "Invalid provider trace")
    phases = [row.get("phase") for row in calls]
    chain = [phase for phase in phases if phase != "metadata"]
    ok = (test["ok"] and test["cases"] == {TEST: "ok"} and checks == ORACLES
          and body.count("ORACLE test=") == len(ORACLES)
          and body.count(f"BOUND-GOAL-REAL model=deepseek/{MODEL} ") == 1
          and chain == STEPS
          and all(row.get("model") == MODEL and len(bytes.fromhex(row["request"])) == 32 for row in calls))
    return dict(ok=ok, test=test, checks=checks, phases=phases, harness=status["harness"],
                stderr=sha(stderr), calls=sha(path), status=sha(directory / "status.json"))


def summarize(root):
    arms = {arm: observation(root / arm) for arm in "AB"}
    return dict(arms=arms, passed=all(row["ok"] for row in arms.values()),
                manifest=sha(root / "manifest.json"), release_eligible=False)


def check(root, arms, anchor):
    require(json.loads((root / "manifest.json").read_bytes()) == manifest(arms, anchor),
            "Stale DeepSeek replay inputs")
    result = summarize(root)
    require(result == json.loads((root / "report.json").read_bytes()), "Changed DeepSeek replay evidence")
    return result["passed"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("baseline", "candidate", "anchor", "out"):
        parser.add_argument("--" + key, required=True, type=Path)
    args = parser.parse_args()
    root = args.out.resolve()
    pairs = {"A": args.baseline.resolve(strict=True), "B": args.candidate.resolve(strict=True)}
    arms = {arm: identity(pair / ("aster" + EXE)) for arm, pair in pairs.items()}
    options = contracts.rust_options(args.anchor)
    pins = manifest(arms, args.anchor)
    root.mkdir(parents=True, mode=0o700)
    dump(root / "manifest.json", pins)
    for arm, pair in pairs.items():
        directory = root / arm
        directory.mkdir()
        test = contracts.link(options, SUITE, directory, pair / ("aster-acp" + EXE))
        discovered = subprocess.check_output([test, "--ignored", "--list", "--exact", TEST, "--format=terse"])
        require(discovered.splitlines() == [f"{TEST}: test".encode()], "Wrong bound-goal harness")
        started = time.monotonic()
        code = run(pair, test, directory)
        dump(directory / "status.json", dict(returncode=code, seconds=round(time.monotonic() - started, 4),
                                              harness=sha(test)))
        test.unlink()
        require(identity(pair / ("aster" + EXE)) == arms[arm], "Pair changed during replay")
        row = observation(directory)
        print(arm, TEST, row["ok"], row["checks"], flush=True)
    dump(root / "report.json", summarize(root))
    return 0 if check(root, arms, args.anchor) else 1


if __name__ == "__main__":
    raise SystemExit(main())
