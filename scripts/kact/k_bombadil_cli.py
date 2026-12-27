"""Run or independently audit three offline Bombadil trials of a pure K CLI pair.

python3 -B scripts/kact/k_bombadil_cli.py --pair <candidate/bin> --out <fresh-dir>
Repeat with --audit to decode and verify the saved binary traces without running Aster.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager, ExitStack
from http.server import ThreadingHTTPServer
import hashlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import threading

import replay
import tui_cli_checks as cli
import tui_doctor as doctor
import tui_env
import tui_models
import tui_session_registry as registry
import tui_sessions
import tui_usage as usage
from live_cli import require
from toolchain import ROOT, TARGET, sha

SPEC = ROOT / "tests/bombadil/k_cli.ts"
DRIVER = Path(__file__).resolve()
RUNS = 3
HELP = ("env", "env show", "env set", "env unset", "version", "models", "usage", "sessions", "sessions list", "sessions search", "sessions delete", "export",
        "doctor", "inspect", "setup", "mcp", "mcp add", "mcp list", "mcp enable", "mcp disable",
        "mcp remove", "mcp doctor")
MODEL_CASES = {"default": ([], {}), "multiple": ([], {}), "unexpected": (["invalid"], {}),
               "empty": ([], {}), "empty-key": ([], {"ASTER_API_KEY": ""})}
for key in ("ASTER_API_KEY", "GROK_CODE_ASTER_API_KEY", "GROK_DEPLOYMENT_KEY"):
    MODEL_CASES[key] = ([], {key: "synthetic-test-value"})

GROUPS = {"arg": cli.CASES, "usage": usage.CASES, "diagnostic": doctor.CASES,
          "help": HELP, "catalog": MODEL_CASES, "search": registry.CASES,
          "workflow": ("identity", "env", "flags", "mcp", "history", "delete", "inventory")}
ACTIONS = [group + ":" + case for group, cases in GROUPS.items() for case in cases]


def engine():
    target = {"darwin-arm64": "aarch64-darwin", "linux-x64": "x86_64-linux",
              "linux-arm64": "aarch64-linux"}[TARGET]
    path = ROOT / "target/k-bombadil/v0.9.0" / ("bombadil-" + target)
    pins = (ROOT / ".kact/bombadil-v0.9.0.sha256").read_text("ascii").splitlines()
    expected = {name: digest for digest, name in map(str.split, pins)}
    require(not path.is_symlink() and sha(path) == expected[path.name], "use locked Bombadil 0.9.0")
    return path


def manifest(pair):
    receipt = json.loads((pair.parent / "pair.json").read_bytes(), object_pairs_hook=cli.unique)
    require(pair.name == "bin" and receipt["schema"] == "aster.k.tui-pair.v1" and
            receipt["target"] == TARGET, "expected native pure K CLI pair")
    hashes = {name: sha(pair / name) for name in ("aster", "aster-acp")}
    require(receipt["binaries"] == hashes and
            sha(pair.parent / "cli-input.json") == receipt["input_sha256"], "candidate hash mismatch")
    files = [DRIVER, SPEC, *(Path(m.__file__) for m in
             (replay, cli, doctor, tui_env, tui_models, registry, tui_sessions, usage))]
    return dict(schema="aster.k.bombadil-cli.v1", target=TARGET, bombadil=sha(engine()),
                pair=sha(pair.parent / "pair.json"), binaries=hashes, build_id=receipt["build_id"],
                runtime=receipt["runtime"]["probes"], actions=ACTIONS, runs=RUNS,
                sources={p.relative_to(ROOT).as_posix(): sha(p) for p in files}, release_eligible=False)


def measure_arg(client, case, inputs):
    row = cli.measure(client, case)
    require("error" not in row, case + ": " + row.get("error", ""))
    version = inputs["runtime"]["aster"]["version"]
    if case in {"short-version", "upper-version", "long-version", "version", "v"}:
        require(row["output"] == version + "\n", "wrong version")
    elif case == "version-json":
        require(row["output"] == dict(product="Aster", currentVersion=version.removeprefix("aster "),
                                      channel="unknown"), "wrong version JSON")
    elif case.startswith("non-tty") or case == "direct-mode":
        model = "second/alternate" if case == "non-tty-model" else "selected at interactive startup"
        require(row["output"] == "Aster " + version.removeprefix("aster ") + "\nmodel: " + model +
                "\nInteractive TUI requires terminal input and output.\n", "wrong non-interactive banner")
    return row


def measure_usage(client, case):
    argv, expected = usage.CASES[case]
    row = usage.measure(client, argv)
    require(row["unchanged"] and row["exit"] == expected, "usage changed state or status")
    if expected:
        require(row["stderr"] and not row["stdout"], "missing usage diagnostic")
    elif case == "help":
        require("Usage: aster usage" in row["stdout"], "missing usage help")
    else:
        data = json.loads(row["stdout"], object_pairs_hook=cli.unique)
        turns = [t["turnNumber"] for t in data["turns"]]
        expected_turns = {"all": [1, 7], "turn": [7], "explicit-plus": [7],
                          "defaults": [], "zero": [0], "unicode": [0]}[case]
        require(not row["stderr"] and turns == expected_turns, "usage turn selection")
        total = data["session"]["totalTokens"]
        if argv[0] == usage.ID:
            require(data["sessionId"] == usage.ID and total == 460, "usage ledger drift")
        else:
            require(total == 0, "bad usage defaults")
    return dict(exit=expected, unchanged=True, streams=cli.digest(row))


@contextmanager
def fixture(client):
    with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(("127.0.0.1", 0), replay.Model) as model:
        root = Path(tmp).resolve()
        work = root / "中文 项目"
        work.mkdir()
        env = replay.test_environment(root, model.server_port)
        env.update(ASTER_DISABLE_CODEX_ACCOUNT="1", ASTER_DISABLE_QUARK_ACCOUNT="1")
        model.requests = []
        worker = threading.Thread(target=model.serve_forever, args=(.02,), daemon=True)
        worker.start()

        def invoke(*args, status=0, binary=client, diagnostic=""):
            row = tui_sessions.invoke(binary, args, work, env)
            require(row["status"] == status, "unexpected status for " + args[0])
            require((row["stderr"] == diagnostic) if status == 0 else (row["stderr"] and not row["stdout"]),
                    "unexpected output streams for " + args[0])
            return row["stdout"]

        try:
            yield root, work, env, model, invoke
        finally:
            model.shutdown()
            worker.join()


def history(root, work, model, invoke):
    require(invoke("sessions", "list") == "No sessions found.\n", "unclean profile")
    sid = ""
    previous = []
    selectors = [[], ["--continue"], ["--resume"], ["--load"], ["-c"], ["-r"]]
    for step, args in enumerate(selectors):
        if args and args[0] in ("--resume", "--load", "-r"):
            args.append(sid)
        prompt = f"第{step + 1}轮，请继续。"
        data = json.loads(invoke(*args, "-p", prompt, "--output-format", "json"),
                          object_pairs_hook=cli.unique)
        if not sid:
            sid = cli.read_uuid(data["sessionId"])
        require(data["sessionId"] == sid and data["text"] == cli.ANSWER and
                data["stopReason"] == "end_turn" and data["outcome"] == "completed", "resume result")
        streams = [r for r in model.requests if r.get("stream") is True]
        previous.append(("user", prompt))
        require(len(streams) == step + 1 and
                [(m["role"], m["content"]) for m in streams[-1]["messages"]
                 if m["role"] != "system"] == previous, "lost or duplicated prior messages")
        previous.append(("assistant", cli.ANSWER))

    transcripts = list((root / ".aster/sessions").glob("*/*/updates.jsonl"))
    require(len(transcripts) == 1 and transcripts[0].parent.name == sid, "split conversation")
    before, requests = sha(transcripts[0]), len(model.requests)
    markdown = invoke("export", sid)
    for role, text in previous:
        require("## " + role.title() in markdown and text in markdown, "export omitted a message")
    require(markdown.count("## User") == markdown.count("## Assistant") ==
            markdown.count(cli.ANSWER) == len(selectors), "incorrect transcript length")
    exports = {}
    target = work / "existing.md"
    target.write_text("old contents" * 200, encoding="utf-8")
    for name, path in [("导出/副本.md", work / "导出/副本.md"), ("~/保存.md", root / "保存.md"),
                       (str(target), target)]:
        destination = str(path) if name.startswith("~/") else name
        require(not invoke("export", sid, name, diagnostic=f"Conversation exported to {destination}\n"),
                "file export wrote to stdout")
        require(path.read_bytes() + b"\n" == markdown.encode(), "export byte mismatch")
        exports[path.name] = sha(path)
    invoke("export", "absent", status=1)
    invoke("export", status=2)
    require(sha(transcripts[0]) == before and len(model.requests) == requests, "export mutated history")
    return dict(turns=len(selectors), session=sid, transcript=before, exports=exports)


def mcp(root, invoke):
    def inventory():
        return json.loads(invoke("mcp", "list", "--json"), object_pairs_hook=cli.unique)
    require(inventory() == [], "nonempty MCP configuration")
    require(json.loads(invoke("--debug", "--debug-file", "mcp.log", "mcp", "list", "--json")) == [],
            "debug flags changed MCP list")
    diagnostics = json.loads(invoke("mcp", "doctor", "--json"))
    require(diagnostics["servers"] == [] and diagnostics["sources"], "dirty MCP profile")
    invoke("mcp", "add", "fixture", "--", "synthetic-tool", "--version")
    target = root / ".aster/config.toml"
    states = []
    for action in ("add", "disable", "enable"):
        if action != "add":
            invoke("mcp", action, "fixture")
        require(inventory() == [dict(command="synthetic-tool", args=["--version"],
                enabled=action != "disable", name="fixture", scope="user")], "MCP edit did not persist")
        states.append(sha(target))
    require(states[0] != states[1] and states[1] != states[2], "MCP declaration unchanged")
    invoke("mcp", "remove", "fixture")
    require(not inventory(), "MCP removal failed")
    invoke("mcp", "remove", "fixture", status=1)
    url = "http://127.0.0.1:1/mcp"
    invoke("mcp", "add", "--scope", "project", "--transport", "http", "sample", url)
    require(inventory() == [dict(url=url, enabled=True, name="sample", scope="project")],
            "missing project-scoped MCP entry")
    invoke("mcp", "remove", "sample")
    require(not inventory(), "project-scoped MCP removal failed")
    return dict(config=states, removed=True, project=True)


def identity(client, inputs, invoke):
    probes = inputs["runtime"]
    for binary in (client, client.with_name("aster-acp")):
        require(invoke("--build-id", binary=binary).strip() == inputs["build_id"] and
                invoke("--version", binary=binary).strip() == probes[binary.name]["version"],
                "wrong binary identity")
    # Short help condenses possible values. Long help and the help verb use
    # the same full text as the independent --help runtime probe.
    short = "8b9b1c9eced98f1d3a811d055ecc71bee21f5b6dafb9b3bdde27928593796563"
    for args in (["-h"], ["--help"], ["help"]):
        text = invoke(*args)
        require("Usage: aster " in text and hashlib.sha256(text.encode()).hexdigest() ==
                (short if args == ["-h"] else probes["aster"]["help"]), "root help changed")
    notices = invoke("--third-party-notices")
    require("KTUI" in notices and "K runtime" in notices, "missing pure K notices")
    return dict(build=inputs["build_id"], notices=cli.digest(notices))


def flags(model, invoke):
    require(invoke("--leader-socket", "local.sock", "sessions", "list") == "No sessions found.\n",
            "leader option changed empty inventory")
    invoke("version", "--json", "--json", status=2)
    rejected = [("--unknown",), ("--plan", "--no-plan"), ("--plan", "--plan"), ("--yolo", "--yolo"),
                ("--permission-mode",), ("--permission-mode", "missing"), ("--permission-mode", "auto", "--permission-mode", "default")]
    for args in rejected:
        invoke(*args, status=2)
    modes = ("default", "auto", "bypassPermissions", "plan")
    guards = ("--plan", "--no-plan", "--yolo", "--no-alt-screen", "--fullscreen", "--minimal",
              *("--permission-mode=" + mode for mode in modes))
    for flag in guards:
        require("Interactive TUI requires" in invoke(flag), "missing nonterminal guard")
    for option in ("--reasoning-effort", "--effort"):
        require(invoke("-m", "mock/gpt", option, "high", "-p", replay.QUESTION) ==
                cli.ANSWER + "\n", "wrong output for effort selection")
    streams = [r for r in model.requests if r.get("stream") is True]
    require(len(streams) == 2 and all(r["model"] == "gpt" and
            r["messages"][-1] == dict(role="user", content=replay.QUESTION) for r in streams), "effort inputs")
    return dict(streams=len(streams), guardFlags=len(guards), denied=1 + len(rejected))


class Trial:
    """Each operation owns its fixtures. Registry queries share one immutable history."""

    def __init__(self, pair, stack):
        self.client = pair / "aster"
        self.inputs = manifest(pair)
        self.stack = stack
        self.seed = None

    def inventory(self, case):
        if self.seed is None:
            root, work, env, model, invoke = self.stack.enter_context(fixture(self.client))
            env["GROK_HOME"] = str(root / ".aster")
            sid = tui_sessions.populate(root, work, env, self.client)
            require(sum(r.get("stream") is True for r in model.requests) == 1, "inventory seed")
            self.seed = (root, work, env, model, invoke, sid, len(model.requests),
                         doctor.snapshot(root / ".aster/sessions"))
        root, work, env, model, invoke, sid, requests, before = self.seed
        if case == "inventory":
            rows = invoke("sessions", "list")
            require(rows.count(sid) == 1 and "Label: Alpha" in rows and "Label: Beta" in rows and
                    "Hidden" not in rows and "Visible fallback" in rows, "session visibility")
            require(sid in invoke("sessions", "list", "-n1") and
                    "No sessions found." in invoke("sessions", "list", "--limit=0"), "session limits")
            for args in (["list", "--json"], ["list", "-n"], ["list", "--limit", "abc"],
                         ["list", "-n", "-1"], ["search"]):
                invoke("sessions", *args, status=2)
            result = dict(visible=cli.digest(rows), rejected=5)
        else:
            result = registry.execute(self.client, sid, work, env, **registry.CASES[case])
            require(not result["faults"], f"search {case}: {result['faults']}")
        require(before == doctor.snapshot(root / ".aster/sessions") and len(model.requests) == requests,
                "inventory modified saved sessions or called model")
        return result

    def measure(self, name):
        group, case = name.split(":", 1)
        client = self.client
        if group == "arg":
            return measure_arg(client, case, self.inputs)
        if group == "usage":
            return measure_usage(client, case)
        if group == "catalog":
            result = tui_models.exercise(client, case, *MODEL_CASES[case])
            require(result["status"] == (2 if case == "unexpected" else 0), "catalog status")
            return result
        if group == "diagnostic":
            with tempfile.TemporaryDirectory() as tmp:
                row, _ = doctor.measure(client, Path(tmp).resolve() / "test", case, secrets.token_hex(16).encode())
                require(not row["faults"], f"diagnostic {case}: {row['faults']}")
                return row
        if group == "search" or case == "inventory":
            return self.inventory(case)
        if case == "env":
            rows = tui_env.measure(client)
            require(len(rows) == 36 and all(r["status"] == r["expected"] for r in rows.values()) and
                    rows["merged-json"]["semantic_match"], "environment status or merged variables")
            require(rows["set-global"]["user"] and rows["set-local"]["project"] and
                    rows["set-local"]["user"] == rows["set-global"]["user"] and
                    rows["replace"]["project"] != rows["show-values"]["project"], "env write scope")
            return rows
        with fixture(client) as (root, work, _, model, invoke):
            if group == "help":
                text = invoke(*case.split(), "--help") if case.startswith("env") else invoke("help", *case.split())
                require("Usage: aster " + case in text, "help topic mismatch")
                return dict(help=cli.digest(text))
            if case == "identity":
                return identity(client, self.inputs, invoke)
            if case == "mcp":
                return mcp(root, invoke)
            if case == "flags":
                return flags(model, invoke)
            if case == "history":
                return history(root, work, model, invoke)
            if case == "delete":
                data = json.loads(invoke("-p", "删除此会话", "--output-format", "json"), object_pairs_hook=cli.unique)
                sid = cli.read_uuid(data["sessionId"])
                summary, = (root / ".aster/sessions").glob(f"*/{sid}/summary.json")
                transcript, = work.rglob(sid + ".jsonl")
                requests = len(model.requests)
                invoke("sessions", "delete", "../" + sid, status=2)
                require(summary.is_file() and transcript.is_file(), "invalid deletion changed records")
                require(invoke("sessions", "delete", sid) == f"Deleted session {sid}\n", "delete status")
                require(not summary.parent.exists() and not transcript.exists(), "incomplete session deletion")
                invoke("sessions", "delete", sid, status=1)
                require(len(model.requests) == requests, "delete reached the model")
                return dict(deleted=sid, requests=requests)
        raise ValueError("unhandled action " + name)


def emit(**data):
    print(json.dumps(data), flush=True)


def drive(pair, path):
    emit(type="initialized", name="aster-k-cli", protocol=0, stall_timeout_ms=360000)
    with path.open("x", encoding="utf-8") as log, ExitStack() as stack:
        trial = Trial(pair, stack)
        pending = ACTIONS.copy()
        last = receipt = None
        while True:
            emit(type="state", state=dict(pending=pending, completed=len(ACTIONS) - len(pending),
                                          total=len(ACTIONS), last=last, receipt=receipt))
            event = json.loads(input())
            if event["type"] == "terminate":
                require(not pending, "incomplete trial")
                return
            name = event["action"]
            require(event["type"] == "apply_action" and name in pending, "invalid external action")
            try:
                row = dict(action=name, result=trial.measure(name))
            except Exception as error:
                print(json.dumps(dict(action=name, error=type(error).__name__)), file=log, flush=True)
                raise
            print(json.dumps(row, ensure_ascii=False), file=log, flush=True)
            pending.remove(name)
            last, receipt = name, cli.digest(row)


def check_trace(records, rows):
    require(len(records) == len(ACTIONS) + 1 and len(rows) == len(ACTIONS), "incomplete trace")
    remaining = list(ACTIONS)
    order = []
    available = set()
    for i, record in enumerate(records):
        name = digest = None
        if i:
            row = rows[i - 1]
            name = row["action"]
            require(set(row) == {"action", "result"} and row["result"] and name in remaining,
                    "failed, repeated or unknown CLI operation")
            order.append(name)
            remaining.remove(name)
            digest = cli.digest(row)
        meta = record["metadata"]
        next_available = {key for key, _ in meta["actions_available"]}
        require(len(next_available) == len(meta["actions_available"]) == len(remaining),
                "missing action choices")
        if i:
            require(available - next_available == {meta["action_taken"]}, "wrong action consumed")
        available = next_available
        require(len(meta["snapshots"]) == 1 and meta["snapshots"][0]["name"] == "state" and
                meta["snapshots"][0]["value"] == meta["state"], "inconsistent observation")
        require(record["index"] == i and meta["action"] == name and meta["violations"] == [] and
                meta["state"] == dict(pending=remaining, completed=i, total=len(ACTIONS),
                                      last=name, receipt=digest), f"trace/receipt mismatch at state {i}")
    return order


def lines(data):
    return [json.loads(line, object_pairs_hook=cli.unique) for line in data.splitlines()]


def audit_run(directory, n, env):
    trace, log, receipts = [directory / f"{n}.{ext}" for ext in ("trace", "log", "jsonl")]
    for file in (trace, log, receipts):
        require(file.is_file() and not file.is_symlink(), "missing or linked trial artifact")
    require(0 < trace.stat().st_size < 16 * 1024 * 1024, "invalid trace size")
    decoded = subprocess.run([engine(), "trace", "--json", trace], timeout=60,
                             env=env, check=True, capture_output=True)
    require(not decoded.stderr, "Bombadil reported a damaged or incomplete trace")
    order = check_trace(lines(decoded.stdout), lines(receipts.read_bytes()))
    return dict(trace=sha(trace), receipts=sha(receipts), log=sha(log),
                order=cli.digest(order), actions=len(order), states=len(order) + 1)


def save(path, data):
    with path.open("x", encoding="utf-8") as f:
        json.dump(data, f, indent=2, sort_keys=True)
        f.write("\n")


def run(pair, out, audit, jobs):
    inputs = manifest(pair)
    if not audit:
        out.mkdir(mode=0o700, parents=True)
        save(out / "inputs.json", inputs)
    require(json.loads((out / "inputs.json").read_bytes()) == inputs, "recorded inputs changed")

    def trial(n):
        with tempfile.TemporaryDirectory(dir=out) as tmp:
            env = dict(HOME=tmp, TMPDIR=tmp, PATH="/usr/bin:/bin", LANG="C.UTF-8", RUST_LOG="warn")
            if not audit:
                cmd = [engine(), "external", "test", "--specification", SPEC, "--exit-on-violation",
                       "--time-limit", "20m", "--output-path", out / f"{n}.trace",
                       "--", sys.executable, "-Bu", DRIVER, "--pair", pair, "--driver", out / f"{n}.jsonl"]
                with (out / f"{n}.log").open("xb") as log:
                    subprocess.run(cmd, timeout=1260, cwd=ROOT, env=env, check=True,
                                   stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
            result = audit_run(out, n, env)
            print(f"CLI trial {n} verified {len(ACTIONS)} operations", flush=True)
        return result

    with ThreadPoolExecutor(max_workers=jobs) as pool:
        results = list(pool.map(trial, range(1, RUNS + 1)))
    require(len({r["order"] for r in results}) == RUNS, "repeated trial ordering")
    require(manifest(pair) == inputs, "inputs changed during the run")
    report = dict(inputs=sha(out / "inputs.json"), runs=results, release_eligible=False,
                  groups={k: len(v) for k, v in GROUPS.items()})
    path = out / "report.json"
    if audit:
        require(json.loads(path.read_bytes()) == report, "audit report mismatch")
    else:
        save(path, report)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pair", required=True, type=Path)
    parser.add_argument("--out", type=Path)
    parser.add_argument("--audit", action="store_true")
    parser.add_argument("--jobs", type=int, choices=range(1, RUNS + 1), default=1)
    parser.add_argument("--driver", type=Path, help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.driver:
        drive(args.pair.resolve(strict=True), args.driver)
    elif args.out:
        run(args.pair.resolve(strict=True), args.out.resolve(), args.audit, args.jobs)
    else:
        parser.error("--out is required")
