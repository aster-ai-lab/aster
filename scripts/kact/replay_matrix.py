"""Run deterministic companion contracts without reading user model credentials.

Each group uses the same two executables as the live profile. The direct wire,
state-machine and scheduling suites also have individual kact recipes. Every
error is retained. Exit 0 requires that every chosen process succeeded, wrote
evidence, and ran with unchanged inputs.
"""
import argparse
import json
from pathlib import Path
import re
import subprocess
import sys

from candidate import dump
from qualification import inputs, require, SCRIPTS
from toolchain import ROOT, EXE, sha


GROUPS = {
    "protocol": ("entrypoints", "wire_contracts", "session_transitions", "command_contracts", "agent_contracts"),
    "providers": ("config_contracts", "provider_contracts"),
    "sessions": ("session_contracts", "history_contracts", "goal_contracts", "goal_events",
                 "review_contracts", "worktree_contracts"),
    "effects": ("tool_contracts", "memory_contracts", "plugin_contracts"),
}
PAIR = frozenset((*GROUPS["protocol"], "config_contracts", "memory_contracts"))


def parameters(name, arms, paths, folder):
    if name == "plugin_contracts":
        return ["--candidate", arms["B"], "--publisher", paths["publisher"]]
    args = (["--baseline", arms["A"], "--candidate", arms["B"]] if name in PAIR else
            ["--arm", "A", arms["A"], "--arm", "B", arms["B"]])
    options = {"worktree_contracts": ["--linked"], "session_contracts": ["--full"],
               "memory_contracts": ["--fixture", paths.get("fixture")]}
    return args + ["--out", folder] + options.get(name, [])


def closure(suites):
    # Include shared test code, including the scripts which transform fixtures.
    modules = set(suites) | {"replay_matrix", "qualification", "session_contracts", "tool_contracts",
                             "candidate", "toolchain", "paired_report"}
    if "plugin_contracts" in modules:
        modules.add("live_features")
    return {module:sha(SCRIPTS / (module+".py")) for module in sorted(modules)}


def run(profile, group):
    paths = inputs(profile, "features" if group == "effects" else "smoke")
    out = paths["out"].parent / ("replay-" + group)
    suites = GROUPS[group]
    arms = {k: (paths[label] / ("aster-acp"+EXE)).resolve(strict=True)
            for k, label in zip("AB", ("baseline", "candidate"))}

    def frozen():
        return dict(schema="aster.k.replay-matrix.v1", group=group, live=False, release_eligible=False,
                    profile=sha(profile), scripts=closure(suites), arms={k:sha(v) for k,v in arms.items()},
                    fixtures={k:sha(paths[k]) for k in ("publisher", "fixture") if k in paths})

    manifest = frozen()
    require(len(set(manifest["arms"].values())) == 2, "identical_arms")
    out.mkdir(mode=0o700, parents=True)
    dump(out / "manifest.json", manifest)
    results = {}
    for name in suites:
        print("Running", name, flush=True)
        folder = out / name
        log = out / (name+".log")
        with log.open("xb") as sink:
            status = subprocess.run([sys.executable, "-u", SCRIPTS/(name+".py"),
                                     *parameters(name, arms, paths, folder)],
                                    cwd=ROOT, stdout=sink, stderr=subprocess.STDOUT).returncode
        files = {p.relative_to(out).as_posix():sha(p) for p in sorted(folder.glob("*.json*")) if p.is_file()}
        if name == "plugin_contracts":
            # unittest writes its evidence to stderr, including the executed test count.
            text = log.read_text()
            declared = re.findall(r"^    def (test_\w+)\(", (SCRIPTS / (name+".py")).read_text(), re.M)
            if (declared and f"Ran {len(declared)} tests in " in text and "skipped=" not in text and
                    all(test+" (" in text for test in declared)):
                files[log.name] = sha(log)
        results[name] = dict(exit=status, evidence=files, log=sha(log), passed=status == 0 and bool(files))
        print(name, "passed" if results[name]["passed"] else "failed", len(files), flush=True)
    require(frozen() == manifest == json.loads((out / "manifest.json").read_bytes()), "replay_inputs_changed")
    require(all(sha(out/filename) == digest for r in results.values() for filename,digest in r["evidence"].items()),
            "replay_outputs_changed")
    passed = all(r["passed"] for r in results.values())
    dump(out / "report.json", dict(manifest=sha(out/"manifest.json"), results=results, passed=passed,
                                    live=False, release_eligible=False))
    return passed


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--group", choices=GROUPS, required=True)
    parser.add_argument("--profile", required=True, type=Path)
    args = parser.parse_args()
    raise SystemExit(int(not run(args.profile, args.group)))
