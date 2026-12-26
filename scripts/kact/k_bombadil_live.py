"""Optional, metered Kimi03/k3.2-flash terminal test. Offline audit never opens the ACL."""
import argparse
import json
import os
from pathlib import Path
import secrets
import signal
import subprocess
import tempfile
import time

import bombadil
import kimi
from k_bombadil_terminal import TEMPLATE, ACTIVE, ESC, READY, WELCOME, check, done, paired, save, sha, step

PROMPT = ("Use only the read tool on sample.txt once. Reply with just the project_code value from that file. "
          "No other tools, commands or writes.")
FOLLOW = "No tools. Reply only with the same code in uppercase."


def steps(code):
    # Allow pending follow-up suggestions to settle before typing or exiting.
    # Dismissing a suggestion restores the regular follow-up placeholder.
    def settle(answer):
        return dict(step("dismiss optional suggestion", ESC, answer, absent=(ACTIVE,)), wait=165)
    return [step("read fixture", PROMPT+"\r", WELCOME), settle(code),
            step("use history", FOLLOW+"\r", code, READY), settle(code.upper()), done(code.upper())]


def digests(text):
    return {kimi.digest((text+suffix).encode()) for suffix in ("", "\n")}


def run(pair, binary, out):
    out.mkdir(mode=0o700, parents=True)
    code = "lotus-" + secrets.token_hex(5)
    spec, trace = out/"terminal.ts", out/"trace.bin"
    spec.write_text(TEMPLATE.read_text().replace("/*SCENARIO*/[]", json.dumps(steps(code))))
    with tempfile.TemporaryDirectory(prefix="k-live-test-") as tmp:
        root = Path(tmp).resolve()
        work, env = kimi.isolated(root)
        fixture = work/"sample.txt"
        contents = "project_code="+code+"\n"
        fixture.write_text(contents)
        meter = kimi.Meter(request_limit=10)
        env.update(PATH=os.pathsep.join([str(pair), "/usr/bin", "/bin"]), TERM="xterm-256color",
                   ASTER_CONFIG=str(meter.overlay(root)), GIT_CEILING_DIRECTORIES=str(root))
        meter.start(dict(prompt=PROMPT, tool_witness=code))
        found = False
        try:
            command = [binary, "terminal", "test", "--time-limit", "115s", "--exit-on-violation",
                       "--columns", "134", "--rows", "39", "--quiescence-timeout-ms", "35",
                       "--output-path", trace, "--specification", spec,
                       "--", pair/"aster", "--fullscreen", "--model", kimi.SELECTED]
            proc = subprocess.Popen(command, env=env, cwd=work, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                    stderr=subprocess.DEVNULL, start_new_session=True)
            try:
                deadline = time.monotonic()+20
                while proc.poll() is None and time.monotonic() < deadline and not found:
                    found = paired(proc.pid, pair/"aster-acp")
                    if not found:
                        time.sleep(.06)
                proc.wait(timeout=130)
            finally:
                if proc.poll() is None:
                    os.killpg(proc.pid, signal.SIGKILL)
                    proc.wait()
        finally:
            rows = meter.stop()
        # A delivered HTTP response alone does not establish that the ACP
        # accepted and persisted a valid title. Retain only its digest.
        titles = [json.loads(path.read_bytes()) for path in root.rglob("automatic-title.json")]
        valid = len(titles) == 1 and isinstance(titles[0], str) and 0 < len(titles[0].strip()) <= 128
        save(out/"run.json", dict(agent=found, exit=proc.returncode, code=code, model=kimi.SELECTED,
                                  saved_title=kimi.digest(titles[0].encode()) if valid else None,
                                  unchanged=fixture.read_text() == contents and
                                  {f.name for f in work.iterdir()} <= {".aster", "sample.txt"},
                                  trace=sha(trace), spec=sha(spec), rows=rows))


def audit(pair, binary, out, meta):
    record = json.loads((out/"run.json").read_text())
    code, rows = record["code"], record["rows"]
    plan = steps(code)
    trace, spec = out/"trace.bin", out/"terminal.ts"
    check(sha(trace) == record["trace"] and sha(spec) == record["spec"] and
          spec.read_text() == TEMPLATE.read_text().replace("/*SCENARIO*/[]", json.dumps(plan)), "changed trace or spec")
    check(record["agent"] and record["exit"] == 0 and record["unchanged"] and
          record["model"] == kimi.SELECTED, "live process or fixture changed")
    main = [r for r in rows if r["stream"]]
    auxiliary = [r for r in rows if not r["stream"]]
    check(len(rows) <= 10 and [r.get("finish") for r in main] == ["tool_calls", "stop", "stop"],
          "expected a read, its result, and a follow-up")
    for row in main:
        check(row.get("status") == 200 and row.get("sent_finish") and row.get("sent_usage") and
              row.get("returned_model") == kimi.MODEL and not row.get("model_changed") and row["has_prompt"]
              and not row.get("error"), "model, delivery or usage mismatch")
    check(not main[0]["witness_visible"] and main[1]["witness_in_tool"], "missing independent file evidence")
    for row, answer in zip(main[1:], (code, code.upper()), strict=True):
        check(row.get("visible_sha256") in digests(answer), "wrong upstream answer")
    check(auxiliary and record.get("saved_title"), "no persisted automatic title")
    for row in auxiliary:
        check(row["model"] == kimi.MODEL and not row.get("model_changed"), "auxiliary model mismatch")
        check(row.get("status") == 200 and row["tools"] == 0 and not row.get("error"),
              "unexpected forced tool or failed auxiliary request")
        check(row.get("sent_finish") and row.get("sent_usage") and not row.get("disconnected") and
              row.get("returned_model") == kimi.MODEL, "auxiliary response not fully delivered")
    states, actions, prev, waiting = 0, [], None, 0
    decoded = subprocess.run([binary, "trace", "--json", trace], env=dict(os.environ, RUST_LOG="warn"),
                             capture_output=True, check=True)
    check(not decoded.stderr, "trace decode warning")
    for line in decoded.stdout.splitlines():
        row = json.loads(line)
        check(row["index"] == states and not row["metadata"]["violations"], "live trace violation")
        states += 1
        m = row["metadata"]
        view = next(s["value"] for s in m["snapshots"] if s["name"] == "ui")
        check(view["cursorOK"] and not view["failed"], "live screen invariant")
        if m["action"] not in (None, "Wait", {"Wait": {}}):
            check(prev and len(actions) < len(plan) and all(marker in prev["text"] for marker in
                  plan[len(actions)]["all"]), "live milestone missing")
            expected = plan[len(actions)]
            check(waiting >= expected.get("wait", 0) and not any(marker in prev["text"] for marker in
                  expected["none"]), "missing wait or still busy")
            actions.append(m["action"]["TypeText"]["text"])
            waiting = 0
        else:
            waiting += 1
        prev = view
    check(actions == [PROMPT+"\r", ESC, FOLLOW+"\r", ESC, "/exit\r"] and
          prev["exit"] == {"code": 0, "signal": None}, "incomplete live flow")
    return dict(build_id=meta["build_id"], binaries=meta["binaries"], model=kimi.SELECTED,
                driver=sha(binary), runner=sha(Path(__file__)), meter=sha(Path(kimi.__file__)),
                trace=sha(trace), receipt=sha(out/"run.json"), states=states, answers=2,
                saved_title=record["saved_title"],
                main=[{k:r.get(k) for k in ("status","returned_model","finish","witness_in_tool","input_tokens",
                                             "output_tokens","sent_usage","visible_sha256")} for r in main],
                auxiliary=[dict(status=r["status"], tools=r["tools"], sent_finish=bool(r.get("sent_finish")),
                                sent_usage=bool(r.get("sent_usage")), disconnected=bool(r.get("disconnected")))
                           for r in auxiliary])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pair", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--live", action="store_true", help="send two synthetic turns through the configured account")
    mode.add_argument("--audit", action="store_true")
    args = parser.parse_args()
    pair, out = args.pair.resolve(), args.out.resolve()
    meta = json.loads((pair.parent/"pair.json").read_text())
    check(meta["schema"] == "aster.k.tui-pair.v1" and
          meta["binaries"] == {n:sha(pair/n) for n in ("aster","aster-acp")}, "candidate mismatch")
    binary = bombadil.install()
    if args.live:
        run(pair, binary, out)
    report = audit(pair, binary, out, meta)
    if args.audit:
        check(report == json.loads((out/"report.json").read_text()), "changed live report")
    else:
        save(out/"report.json", report)
    print("PASS", report["model"], report["states"], report["auxiliary"])


if __name__ == "__main__":
    main()
