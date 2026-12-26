"""Twelve related release-manifest edits, two K TUI restarts and one persisted session."""
import argparse
from contextlib import contextmanager
from http.server import ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import secrets
import signal
import subprocess
import tempfile
import threading
import time

import bombadil
import kimi
from k_bombadil_live import digests
from k_bombadil_terminal import ACTIVE, ESC, READY, TEMPLATE, WELCOME, Provider, check, done, paired, save, sha, step


LIMIT = 50
FILES = ("project.txt", "checks.txt", "release.txt")
LABELS = ("project", "suite", "ticket")
PHASES = (0, 4, 8)


def task(values):
    project, suite, ticket, region, build, corrected, track, rebuilt, lane, final = values
    check(len(set(values)) == 10 and all(re.fullmatch(r"[A-Z][0-9]{5}", v) for v in values),
          "invalid challenge values")
    # The three file values must never appear in any user prompt.
    instructions = [
        ("Maintain a release manifest in this conversation. Set project from project.txt", "project", [project]),
        (f"Set region to {region}", "project/region", [project, region]),
        (f"Set build to {build}", "project/region/build", [project, region, build]),
        (f"Correct region to {corrected}", "project/region/build", [project, corrected, build]),
        ("Resume our release manifest. Set suite from checks.txt", "suite/project", [suite, project]),
        (f"Set track to {track}", "track/build/suite", [track, build, suite]),
        (f"Replace build with {rebuilt}", "project/region/build/suite", [project, corrected, rebuilt, suite]),
        (f"Replace track with {lane}", "region/track/suite", [corrected, lane, suite]),
        ("Resume our release manifest. Set ticket from release.txt", "project/ticket", [project, ticket]),
        ("Audit the current deployment", "ticket/track/build/region", [ticket, lane, rebuilt, corrected]),
        (f"Update region to {final}", "suite/region/build", [suite, final, rebuilt]),
        ("Finalize the manifest using the latest values", "project/region/build/suite/track/ticket",
         [project, final, rebuilt, suite, lane, ticket]),
    ]
    turns = []
    for i, (edit, fields, result) in enumerate(instructions):
        tools = "Read only that file once using read. No other tools." if i in PHASES else "No tools."
        prompt = f"{edit}. {tools} Reply only with the current values in this order: {fields}. " \
                 "Use literal / between values. No labels, spaces or formatting."
        turns.append((prompt, "/".join(result)))
    return turns


def plan_for(turns, start, live):
    plan = []
    for i in range(start, start+4):
        prompt, answer = turns[i]
        required = (turns[i-1][1], READY) if i else (WELCOME,)
        # Separate Esc from the following text even when there is no suggestion.
        plan.append(dict(step(f"send {i+1}", prompt+"\r", *required, absent=(ACTIVE,)), wait=12 if i else 0))
        plan.append(dict(step(f"answer {i+1}", ESC, answer, absent=(ACTIVE,)), wait=165 if live else 2))
    plan.append(dict(done(turns[start+3][1]), wait=12))
    return plan


class LocalModel(Provider):
    """Check the entire history sent by the real K client before returning each fixture response."""
    def do_POST(self):
        s = self.server
        try:
            data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            check(data["model"] == "fixture" and self.path == "/v1/chat/completions", "wrong route")
            self.send_response(200)
            if not data.get("stream"):
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                message = dict(role="assistant", content="{}")
                self.wfile.write(json.dumps(dict(choices=[dict(message=message, finish_reason="stop")])).encode())
                return
            messages = data["messages"]
            users = [m["content"] for m in messages if m["role"] == "user"]
            answers = [m["content"] for m in messages if m["role"] == "assistant" and m.get("content")]
            i = s.completed
            check(users == [t[0] for t in s.turns[:i+1]], f"user history changed on turn {i+1}")
            check(answers == [t[1] for t in s.turns[:i]], f"answer history changed on turn {i+1}")
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            tool = messages[-1]["role"] == "tool"
            s.rows.append(dict(turn=i+1, prior_answers=len(answers), role=messages[-1]["role"]))
            if i in PHASES:
                if not tool:
                    self.call("read", file_path=FILES[i//4])
                    return self.event({}, "tool_calls")
                check(s.values[i//4] in messages[-1]["content"], "wrong file read")
            else:
                check(not tool, "unexpected tool")
            s.completed += 1
            self.event(dict(content=s.turns[i][1]))
            self.event({}, "stop")
        except Exception as exc:
            s.errors.append(str(exc))


@contextmanager
def model(root, env, values, turns, live):
    if live:
        meter = kimi.Meter(request_limit=LIMIT)
        env["ASTER_CONFIG"] = str(meter.overlay(root))
        meter.start(dict(prompt=turns[0][0], tool_witness=values[0], memory_witness=values[0]))
        try:
            yield meter, kimi.SELECTED
        finally:
            meter.stop()
        return
    with ThreadingHTTPServer(("127.0.0.1", 0), LocalModel) as server:
        server.rows, server.errors, server.completed = [], [], 0
        server.values, server.turns = values, turns
        config = root/"fixture.acl"
        config.write_text('import_accounts=[]\nmemory { llm_extraction=false }\n'
                          'providers "local" { api_key="synthetic" base_url="http://127.0.0.1:%d/v1" '
                          'models "fixture" {} }\n' % server.server_port)
        env["ASTER_CONFIG"] = str(config)
        worker = threading.Thread(target=server.serve_forever, args=(.02,), daemon=True)
        worker.start()
        try:
            yield server, "local/fixture"
        finally:
            server.shutdown()
            worker.join()


def journal(work):
    path, = (work/".aster/sessions").glob("*/*/*.jsonl")
    check(path.stem == path.parent.name, "journal identity mismatch")
    entries = [json.loads(line) for line in path.read_bytes().splitlines()]
    check([e["seq"] for e in entries] == list(range(1, len(entries)+1)), "journal sequence gap")
    events = []
    for row in entries:
        name, payload = row["type"], row["payload"]
        if name == "user.message":
            events.append(["prompt", kimi.digest(payload["text"].encode())])
        elif name == "model.turn":
            if payload["kind"] == "text":
                events.append(["answer", kimi.digest(payload["text"].strip().encode())])
            else:
                call = payload["call"]
                events.append(["tool", call["name"], Path(call["args"]["file_path"]).name])
        elif name == "tool.result":
            events.append(["result", payload["ok"]])
        elif name == "turn.complete":
            events.append(["end", payload["terminal"], payload.get("forced_stop")])
    return dict(session=kimi.digest(path.stem.encode()), journal=sha(path), events=events,
                sequence=len(entries))


def run_phase(binary, pair, folder, work, env, selected, plan, start, live):
    folder.mkdir()
    spec, trace = folder/"terminal.ts", folder/"trace.bin"
    spec.write_text(TEMPLATE.read_text().replace("/*SCENARIO*/[]", json.dumps(plan)))
    limit = 230 if live else 35
    cmd = [binary, "terminal", "test", "--time-limit", f"{limit}s", "--exit-on-violation",
           "--columns", "142", "--rows", "42", "--quiescence-timeout-ms", "35",
           "--output-path", trace, "--specification", spec, "--", pair/"aster", "--fullscreen",
           "--model", selected]
    if start:
        cmd.append("--continue")
    begin = time.monotonic()
    proc = subprocess.Popen(cmd, env=env, cwd=work, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL, start_new_session=True)
    found = False
    try:
        while proc.poll() is None and not found and time.monotonic()-begin < 20:
            found = paired(proc.pid, pair/"aster-acp")
            if not found:
                time.sleep(.04)
        proc.wait(timeout=limit+15)
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.wait()
    return dict(agent=found, exit=proc.returncode, resumed=bool(start), elapsed=round(time.monotonic()-begin, 3),
                spec=sha(spec), trace=sha(trace), **journal(work))


def run(binary, pair, out, meta, live):
    out.mkdir(mode=0o700, parents=True)
    values = [f"{c}{secrets.randbelow(90000)+10000}" for c in "PSTRBWLVHD"]
    turns = task(values)
    phases = []
    with tempfile.TemporaryDirectory(prefix="aster-long-") as name:
        root = Path(name).resolve()
        work, env = kimi.isolated(root)
        env.update(PATH=os.pathsep.join([str(pair), "/usr/bin", "/bin"]), TERM="xterm-256color",
                   GIT_CEILING_DIRECTORIES=str(root))
        files = {f: f"{label}={v}\n" for f,label,v in zip(FILES,LABELS,values[:3],strict=True)}
        for f, text in files.items():
            (work/f).write_text(text)
        with model(root, env, values, turns, live) as (server, selected):
            for number,start in enumerate(PHASES):
                server.tool_witness = values[number]
                result = run_phase(binary, pair, out/str(number), work, env, selected,
                                   plan_for(turns, start, live), start, live)
                result["requests"] = len(server.rows)
                phases.append(result)
                print("phase", number+1, "turns", sum(e[0]=="end" for e in result["events"]),
                      "requests", len(server.rows), "exit", result["exit"], "seconds", result["elapsed"], flush=True)
                if result["exit"] or len([e for e in result["events"] if e[0]=="end"]) != start+4:
                    break
        intact = sorted(f.name for f in work.iterdir() if f.name != ".aster") == sorted(files) and all(
            (work/k).read_text()==v for k,v in files.items())
        save(out/"run.json", dict(build_id=meta["build_id"], binaries=meta["binaries"], model=selected,
                                  values=values, phases=phases, rows=server.rows, intact=intact,
                                  errors=getattr(server, "errors", [])))


def trace_audit(binary, folder, phase, plan):
    trace, spec = folder/"trace.bin", folder/"terminal.ts"
    check(sha(trace) == phase["trace"] and sha(spec) == phase["spec"], "changed trace or specification")
    check(spec.read_text() == TEMPLATE.read_text().replace("/*SCENARIO*/[]", json.dumps(plan)),
          "wrong scenario")
    states = actions = waits = 0
    prev = None
    with tempfile.TemporaryFile() as errors, subprocess.Popen([binary, "trace", "--json", trace],
            env=dict(os.environ, RUST_LOG="warn"), stdout=subprocess.PIPE, stderr=errors) as proc:
        try:
            for line in proc.stdout:
                row = json.loads(line)
                m = row["metadata"]
                check(row["index"] == states and not m["violations"], "non-contiguous or failed trace")
                states += 1
                view = next(s["value"] for s in m["snapshots"] if s["name"] == "ui")
                check(view["cursorOK"] and not view["failed"], "terminal invariant")
                action = m["action"]
                if action in (None, "Wait", {"Wait": {}}):
                    waits += 1
                else:
                    check(prev and actions < len(plan), "unplanned input")
                    expected = plan[actions]
                    check(all(s in prev["text"] for s in expected["all"]) and
                          not any(s in prev["text"] for s in expected["none"]), "wrong screen")
                    check(waits >= expected["wait"] and "TypeText" in action and
                          re.fullmatch(expected["keys"], action["TypeText"]["text"]), "wrong input or wait")
                    actions += 1
                    waits = 0
                prev = view
        finally:
            proc.stdout.close()
            proc.wait(timeout=20)
        check(proc.returncode == 0 and not errors.tell(), "trace decoder failed")
    check(actions == len(plan) and prev and prev["exit"] == {"code":0, "signal":None}, "incomplete trace")
    return states


def check_session(record, turns):
    phases = record["phases"]
    check(len(phases) == 3 and len({p["session"] for p in phases}) == 1, "session changed")
    check(len({p["trace"] for p in phases}) == len({p["journal"] for p in phases}) == 3, "reused phase")
    expected = []
    seq = 0
    for n, start in enumerate(PHASES):
        phase = phases[n]
        check(phase["agent"] and phase["exit"] == 0 and phase["resumed"] == bool(start), "bad ACP lifecycle")
        check(phase["sequence"] > seq and phase["elapsed"] > 0, "invalid journal checkpoint")
        seq = phase["sequence"]
        for i in range(start, start+4):
            prompt, answer = turns[i]
            expected.append(["prompt", kimi.digest(prompt.encode())])
            if i == start:
                expected.extend([["tool", "read", FILES[n]], ["result", True]])
            expected.extend([["answer", kimi.digest(answer.encode())], ["end", "narrative", None]])
        check(phase["events"] == expected, f"wrong persisted history at turn {start+4}")


def check_requests(record, turns, live):
    rows = record["rows"]
    if not live:
        expected = [dict(turn=i+1, prior_answers=i, role=role) for i in range(12)
                    for role in (["user", "tool"] if i in PHASES else ["user"])]
        check(rows == expected, "unexpected local conversation")
        return dict(streams=len(rows))
    check(0 < len(rows) <= LIMIT, "live request budget")
    for row in rows:
        check(row["model"] == row.get("returned_model") == kimi.MODEL and not row.get("model_changed"),
              "wrong provider model")
        check(row["status"] == 200 and not row.get("error") and row.get("sent_finish") and
              row.get("sent_usage"), "incomplete provider response")
        if not row["stream"]:
            check(not row.get("disconnected") and row["tools"] == 0, "unexpected auxiliary request")
    start = 0
    for n, first in enumerate(PHASES):
        stop = record["phases"][n]["requests"]
        main = [r for r in rows[start:stop] if r["stream"]]
        start = stop
        check([r.get("finish") for r in main] == ["tool_calls"] + ["stop"]*4, "stream sequence mismatch")
        check(all(r["has_prompt"] for r in main), "missing initial user message")
        check(not main[0]["witness_visible"] and all(r["witness_in_tool"] for r in main[1:]),
              "missing independent read")
        for i, row in enumerate(main[1:], first):
            check(row["recall_present"] and row.get("visible_sha256") in digests(turns[i][1]),
                  f"upstream reply mismatch on turn {i+1}")
    check(start == len(rows), "unaccounted requests")
    return dict(requests=len(rows), streams=15, auxiliary=len(rows)-15, all_http_200=True,
                input_tokens=sum(r["input_tokens"] for r in rows), output_tokens=sum(r["output_tokens"] for r in rows))


def audit(binary, out, meta):
    record = json.loads((out/"run.json").read_bytes())
    check(record["intact"] and not record["errors"], "workspace or provider error")
    check(record["binaries"] == meta["binaries"] and record["build_id"] == meta["build_id"], "build mismatch")
    check(record["model"] in (kimi.SELECTED, "local/fixture"), "unexpected model")
    live = record["model"] == kimi.SELECTED
    turns = task(record["values"])
    check_session(record, turns)
    counts = check_requests(record, turns, live)
    phases = []
    for n, start in enumerate(PHASES):
        phase = record["phases"][n]
        states = trace_audit(binary, out/str(n), phase, plan_for(turns,start,live))
        phases.append(dict(through_turn=start+4, resumed=phase["resumed"], states=states,
                           elapsed=phase["elapsed"], journal=phase["journal"], sequence=phase["sequence"],
                           trace=phase["trace"], spec=phase["spec"]))
    return dict(schema="aster.k.bombadil.long.v1", build_id=meta["build_id"], binaries=meta["binaries"],
                runner=sha(Path(__file__)), engine=sha(binary), meter=sha(Path(kimi.__file__)),
                receipt=sha(out/"run.json"), model=record["model"], live=live, turns=len(turns), restarts=2,
                reads=len(FILES), final_sha256=kimi.digest(turns[-1][1].encode()), phases=phases,
                states=sum(p["states"] for p in phases), seconds=round(sum(p["elapsed"] for p in phases),3),
                release_eligible=False, **counts)


def entry():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--pair", type=Path, required=True)
    p.add_argument("--out", type=Path, required=True)
    group = p.add_mutually_exclusive_group(required=True)
    group.add_argument("--live", action="store_true", help="12 real Kimi turns, at most 50 upstream requests")
    group.add_argument("--fixture", action="store_true")
    group.add_argument("--audit", action="store_true")
    args = p.parse_args()
    pair, out = args.pair.resolve(strict=True), args.out.resolve()
    meta = json.loads((pair.parent/"pair.json").read_text())
    check(meta["schema"]=="aster.k.tui-pair.v1" and
          meta["binaries"] == {n:sha(pair/n) for n in ("aster","aster-acp")}, "candidate mismatch")
    binary = bombadil.install()
    if not args.audit:
        run(binary, pair, out, meta, args.live)
    result = audit(binary, out, meta)
    if args.audit:
        check(result == json.loads((out/"report.json").read_text()), "changed report")
    else:
        save(out/"report.json", result)
    print("PASS",result["model"],result["turns"],result["states"])


if __name__ == "__main__":
    entry()
