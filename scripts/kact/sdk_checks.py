"""Run or audit the complementary offline SDK matrix through Bombadil external."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import bombadil
import quality
import quality_external as baseline
import sdk_scenarios
from candidate import dump, select_modules, source_identity
from quality_external import require
from sdk_schema import declarations
from toolchain import EXE, ROOT, TARGET, install, sha

HERE = Path(__file__).resolve().parent
EDGE_SOURCE = HERE / "sdk_edges.k"
EDGES = ("session.cancel", "session.tool_definitions", "session.git", "session.tool:download",
         "session.tool:web_search", "session.tool:web_fetch", "session.tool:code_symbols",
         "session.tool:code_navigation", "session.tool:code_diagnostics", "session.tool:use_runtime_task",
         "session.tool:program", "agent_protocol.start", "agent_protocol.cancel", "agent_protocol.recover",
         "agent_protocol.events", "moli.default", "moli.ensure", "moli.packaged")
ACTIONS = (*baseline.ACTIONS["sdk"], *sdk_scenarios.SCENARIOS, *EDGES)
REJECTED = ("session.git", "session.web_search", "session.tool:web_search", "session.tool:web_fetch", "session.tool:download")
REPLAYS = ("agent_protocol.start", "agent_protocol.recover")
# Exact action witnesses, not inferred from API prefixes or the inventory.
WITNESSES = {
    "context_alnum": ("agent.create", "agent.session", "agent.resume_session", "agent.close", "session.send",
                      "session.run", "session.stream", "session.history", "session.save"),
    "direct": ("session.tool", "session.governed_tool", "session.read_file", "session.write_file", "session.ls",
               "session.edit_file", "session.patch_file", "session.bash", "session.glob", "session.grep"),
    "mcp": ("session.add_mcp", "session.remove_mcp", "session.mcps"),
    "skill": ("session.add_skill", "session.skill_names"),
    "artifact": ("session.get_artifact",),
    "governance": ("session.register_hook", "session.set_budget_guard"),
    "verification": ("session.verify_commands",),
    "memory supported unsupported memory_empty memory_array memory_sse":
        ("session.memory", "session.remember", "session.recall", "session.memory_stats"),
    "attachment": ("session.send_with_attachments",),
    "steer_allow steer_deferred": ("session.steer", "session.confirm_tool_use"),
    "interrupt": ("session.interrupt", "session.run_control_snapshot", "session.pending_confirmations"),
    "batch": ("session.tool:batch",),
    "retrieval": ("session.workspace_retrieval_status", "session.semantic_search", "session.hybrid_search"),
    "worker": ("session.task",),
    "worker_fanout": ("session.tasks", "session.register_worker_agent", "session.subagent_tasks"),
    "external hybrid": ("session.task_scheduler_stats", "session.task_scheduler_health", "session.model_generation_pool_health",
                        "session.model_middleware_health", "session.queue_stats", "session.set_lane_handler"),
    "retrieval runtime": ("session.runs", "session.run_snapshot", "session.run_events", "session.run_event_page"),
    "steer_allow": ("session.active_tools",),
    "web_budget": ("session.web_search",),
    "package": ("session.package_binding", "session.current_package_binding"),
    "program": ("session.program",),
    "agent_release": ("release.admit", "release.bind_publication", "release.verify"),
}


def coverage(descriptor):
    require(declarations(descriptor) == baseline.SDK_SCHEMA.read_text(encoding="utf-8"), "SDK descriptor drift")
    names = dict.fromkeys(op for group in descriptor["capabilities"] for op in group["operations"])
    tests = {op: actions.split() for actions, operations in WITNESSES.items() for op in operations}
    require(len(tests) == sum(map(len, WITNESSES.values())) == 64 and tests.keys().isdisjoint(EDGES),
            "duplicate operation binding")
    tests.update({name: [name] for name in EDGES})
    require(names.keys() == tests.keys() and len(names) == 82 and len(ACTIONS) == len(set(ACTIONS))
            and {item for actions in tests.values() for item in actions} == set(ACTIONS)-{"inventory"},
            "SDK operations or test actions changed")
    return {name: tests[name] for name in names}


def build_edges(compiler, sources, manifest, out):
    # Use the same platform selection, lock and source set as quality_external.build_sdk.
    with tempfile.TemporaryDirectory(dir=out.parent) as tmp:
        project = Path(tmp)/"k"
        for path, pin in (sources | manifest["probes"]).items():
            if path.startswith("k/"):
                dest = Path(tmp)/path
                dest.parent.mkdir(exist_ok=True, parents=True)
                shutil.copyfile(ROOT/path, dest)
                require(sha(dest) == pin, "SDK source drift")
        lock = select_modules(compiler, project, TARGET, False)
        require(lock == manifest["target_lock"], "SDK target lock drift")
        script = Path("tests/sdk_edges.k")
        require(not (project/script).exists(), "edge test entry collision")
        shutil.copyfile(EDGE_SOURCE, project/script)
        env = dict(os.environ, K_HOME=str(Path(tmp)/".klang"))
        subprocess.run([compiler, "build", script, "--offline", "--debug", "-o", out], cwd=project, env=env,
                       check=True, timeout=90 * 60)


def edge(binary, compiler, action, root):
    client = root/("fixture-client"+EXE)
    client.hardlink_to(binary)
    stub = root/"moli"/("moli"+EXE)
    if action in ("moli.ensure", "moli.packaged"):
        stub.parent.mkdir()
        stub.write_bytes(b"fixture")
        stub.chmod(0o700)
    env = sdk_scenarios.environment(root)
    env.update(PROBE_MOLI_FILE=str(stub), PATH=os.pathsep.join([str(compiler.parent), env["PATH"]]))
    proc = subprocess.run([client, action], cwd=root, env=env, capture_output=True, timeout=45)
    require(proc.returncode == 0 and not proc.stderr and proc.stdout.strip() == ("OK " + action).encode(),
            "failed K probe " + action)
    return hashlib.sha256(proc.stdout).hexdigest()


def drive(probe, binary, compiler, path):
    pending, passed, evidence = list(ACTIONS), [], {}
    baseline.emit(type="initialized", name="aster-sdk-checks", protocol=0, stall_timeout_ms=90000)
    while True:
        baseline.emit(type="state", state=dict(remaining=pending, passed=passed, total=len(ACTIONS)))
        event = json.loads(input())
        if event["type"] == "terminate":
            break
        action = event["action"]
        require(event["type"] == "apply_action" and action in pending, "invalid or duplicate action")
        with tempfile.TemporaryDirectory(prefix="SDK 复核 ", dir=path.parent) as name:
            root = Path(name)
            if action in EDGES:
                evidence[action] = edge(binary, compiler, action, root)
            elif action in baseline.ACTIONS["sdk"]:
                baseline.sdk_check(probe, action, root)
            else:
                evidence[action] = sdk_scenarios.exercise(probe, action, root)
        pending.remove(action)
        passed.append(action)
        if not pending:
            dump(path, dict(passed=passed, checked=evidence, probe=sha(probe), edges=sha(binary),
                            release_eligible=False))


def validate(row, probe_hash, edge_hash):
    require(row["release_eligible"] is False and row["probe"] == probe_hash and row["edges"] == edge_hash
            and sorted(row["passed"]) == sorted(ACTIONS), "missing steps or wrong SDK")
    checks = row["checked"]
    require(checks.keys() == set(EDGES) | set(sdk_scenarios.SCENARIOS), "incomplete SDK observations")
    for action, digest in checks.items():
        require(len(digest) == 64 and bytes.fromhex(digest).hex() == digest, "invalid SDK digest")
        if action in EDGES:
            require(digest in {hashlib.sha256(("OK " + action + ending).encode()).hexdigest()
                               for ending in ("", "\n", "\n\n", "\r\n", "\r\n\r\n")}, "wrong edge response")


def inspect(engine, directory, n, identity):
    receipt = directory/f"{n}.json"
    trace = directory/f"{n}.trace"
    require(all(p.is_file() and not p.is_symlink() and 0 < p.stat().st_size <= 1024*1024
                for p in (receipt, trace)), "invalid SDK evidence")
    row = json.loads(receipt.read_bytes())
    validate(row, identity["binary"], identity["edges"])
    decoded = subprocess.run([engine, "trace", "--json", trace], capture_output=True, timeout=30,
                             env=dict(os.environ, RUST_LOG="warn"), check=True)
    require(not decoded.stderr, "incomplete SDK trace")
    quality.check_trace([json.loads(line) for line in decoded.stdout.splitlines()], ACTIONS, row["passed"])
    return dict(trace=sha(trace), receipt=sha(receipt), count=len(row["passed"]))


def inputs(probe, compiler, engine):
    data = quality.inputs("sdk", probe)
    manifest = json.loads((probe.parent/"build.json").read_bytes())
    files = [p for part in ("verification", "tests") for p in (ROOT/"k"/part).rglob("*.k")]
    files += list((ROOT/"k/packages").rglob(".gitignore"))
    require(manifest["release_eligible"] is False and manifest["compiler"] == sha(compiler) and
            manifest["probes"] == {p.relative_to(ROOT).as_posix(): sha(p) for p in files}, "SDK build mismatch")
    data["harness"].update({p.name: sha(p) for p in [Path(__file__), HERE/"sdk_scenarios.py", EDGE_SOURCE,
                                                  sdk_scenarios.ASSET]})
    return dict(data, domain="sdk-checks", bombadil=sha(engine), manifest=sha(probe.parent/"build.json"))


def run(probe, out, audit=False):
    probe, out = probe.resolve(strict=True), out.resolve()
    require(out.is_relative_to(ROOT/"target"), "expected a target directory")
    compiler, engine = install(), bombadil.install()
    start = inputs(probe, compiler, engine)
    descriptor = json.loads(subprocess.check_output([probe, "inventory"], timeout=20))
    operations = coverage(descriptor)
    binary = out/("sdk-edges"+EXE)
    if not audit:
        out.mkdir(mode=0o700, parents=True)
        sources, digest = source_identity()
        require(digest == start["k_sources"], "SDK inputs changed")
        build_edges(compiler, sources, json.loads((probe.parent/"build.json").read_bytes()), binary)
    return check_runs(probe, out, compiler, engine, start, operations, audit)


def check_runs(probe, out, compiler, engine, start, operations, audit):
    binary = out/("sdk-edges"+EXE)
    require(binary.is_file() and not binary.is_symlink(), "missing edge binary")
    identity = dict(start, edges=sha(binary))
    runs = []
    for n in range(quality.RUNS):
        if not audit:
            cmd = [engine, "external", "test", "--specification", baseline.SPEC, "--exit-on-violation",
                   "--time-limit", "420s", "--output-path", out/f"{n}.trace", "--", sys.executable, Path(__file__),
                   "--probe", probe, "--out", out, "--drive", out/f"{n}.json", "--compiler", compiler]
            with (out/f"{n}.log").open("xb") as log:
                subprocess.run(cmd, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT, check=True, timeout=500)
        runs.append(inspect(engine, out, n, identity))
    require(len({r["trace"] for r in runs}) == quality.RUNS, "reused SDK traces")
    require(identity == dict(inputs(probe, compiler, engine), edges=sha(binary)), "SDK input drift")
    report = dict(schema="aster.k.sdk-checks.v1", **identity, runs=runs, operations=operations,
                  refusal_only=list(REJECTED), replay_only=list(REPLAYS), moli_browser_launched=False)
    if audit:
        require(report == json.loads((out/"report.json").read_bytes()), "changed SDK report")
    else:
        dump(out/"report.json", report)
    print("SDK checks", len(operations), "operations", len(runs), "runs", sum(r["count"] for r in runs), "actions")
    return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--probe", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--audit", action="store_true")
    parser.add_argument("--drive", type=Path, help=argparse.SUPPRESS)
    parser.add_argument("--compiler", type=Path, help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.drive:
        drive(args.probe, args.out/("sdk-edges"+EXE), args.compiler, args.drive)
    else:
        run(args.probe, args.out, args.audit)
