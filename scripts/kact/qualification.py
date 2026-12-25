"""Run a frozen, matched pair against one local qualification profile.

The workflow only accepts filesystem paths. Credentials, task IDs, model names,
commands, thresholds and environment overrides cannot be supplied by a profile.
"""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys

import kimi
from candidate import dump
from live_cli import identity, require
from paired_run import utc
from toolchain import EXE, ROOT, sha


SWAPS = ("history", "memory", "stalled_goal", "completed_goal", "imported_goal", "tool_output")
NEEDS = {
    "smoke": (), "primary": (), "switch": (),
    "protocols": (), "browser": ("browser",),
    "features": ("fixture", "publisher", "lsp"),
    "client-tui": ("anchor",),
    "client-desktop": ("desktop_host", "browser_python", "browsers"),
    "native-tui": ("test", "helper", "lsp"),
}
BASE = {"baseline", "candidate", "out"}
DIRECTORIES = {"baseline", "candidate", "lsp", "browsers"}
SCRIPTS = Path(__file__).resolve().parent


def unique(pairs):
    result = dict(pairs)
    require(len(pairs) == len(result), "duplicate_profile_key")
    return result


def inputs(profile, phase):
    spec = json.loads(profile.read_text(encoding="utf-8"), object_pairs_hook=unique)
    allowed = BASE.union(*NEEDS.values())
    require(type(spec) is dict and BASE.union(NEEDS[phase]) <= spec.keys() <= allowed,
            "unknown_or_missing_profile_field")
    require(all(type(value) is str and value.strip() and "\0" not in value for value in spec.values()),
            "invalid_profile_path")
    paths = {}
    for key in sorted(BASE.union(NEEDS[phase])):
        path = (ROOT / spec[key]).absolute()
        if key == "out":
            paths[key] = path.resolve() / phase
            continue
        require(path.is_dir() if key in DIRECTORIES else path.is_file(), "missing_" + key)
        # Resolving the final symlink would bypass the browser virtualenv.
        paths[key] = path if key == "browser_python" else path.resolve(strict=True)
    require(paths["baseline"] != paths["candidate"], "identical_arms")
    return paths


def pairs(paths):
    arms = {name: identity(paths[key] / ("aster" + EXE)) for name, key in zip("AB", ("baseline", "candidate"))}
    require(arms["A"]["acp_sha256"] != arms["B"]["acp_sha256"]
            and arms["A"]["build_id"] != arms["B"]["build_id"], "identical_arms")
    return arms


def plan(phase, paths, resume):
    require(not resume or phase not in ("native-tui", "switch", "protocols", "browser"), "phase_does_not_support_resume")
    agent = [paths[key] / ("aster-acp" + EXE) for key in ("baseline", "candidate")]
    tui = [p.with_name("aster" + EXE) for p in agent]
    paired = ["--baseline", agent[0], "--candidate", agent[1]]
    out = paths["out"]
    common = ["--live", "--out", out] + (["--resume"] if resume else [])
    if phase in ("primary", "smoke"):
        subset = ["--repeat", "1", "--tasks", "python-02,chinese-03,read_reason-03"] if phase == "smoke" else []
        yield "paired_run", [*common, *paired, *subset], out, "sealed.json"
        yield "paired_report", [out] + (["--require-pass"] if phase == "primary" else []), out, "report.json"
    elif phase == "features":
        yield "live_features", [*common, "--meter", "--arm", "A", agent[0], "--arm", "B", agent[1],
                                "--fixture", paths["fixture"], "--publisher", paths["publisher"]], out, "report.json"
        yield "feature_report", [out], out, "capabilities.json"
    elif phase == "protocols":
        yield "provider_kimi", [*common, *paired], out, "report.json"
    elif phase == "browser":
        yield "provider_browser", [*common, *paired, "--browser", paths["browser"]], out, "report.json"
    elif phase == "client-tui":
        yield "client_trials", [*common, "--client", "tui", "--baseline", tui[0], "--candidate", tui[1],
                                 "--anchor", paths["anchor"]], out, "report.json"
    elif phase == "client-desktop":
        yield "client_trials", [*common, "--client", "desktop", *paired, "--host", paths["desktop_host"]], out, "report.json"
    elif phase == "native-tui":
        yield "tui_gates", [*common, "--test", paths["test"], "--helper", paths["helper"], "--lsp", paths["lsp"],
                            "--arm", "A", tui[0], "--arm", "B", tui[1]], out, "report.json"
    elif phase == "switch":
        for scenario in SWAPS:
            folder = out / scenario
            yield "live_interchange", ["--live", "--out", folder, *paired, "--scenario", scenario], folder, "report.json"
    else:
        raise ValueError("unknown_phase")


def run(profile, phase, resume=False):
    paths = inputs(profile, phase)
    commands = list(plan(phase, paths, resume))
    out = paths["out"]
    out.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    marker = out.with_suffix(".inputs.json")
    result = out.with_suffix(".result.json")
    require(not result.exists(), "already_finished")
    definition = dict(schema="aster.k.qualification.v1", phase=phase, arms=pairs(paths), model=kimi.spec(),
                      profile=sha(profile), workflow=sha(Path(__file__)), release_eligible=False,
                      checks={key: sha(path) for key, path in paths.items() if key not in DIRECTORIES | {"out"}},
                      scripts={name: sha(SCRIPTS / (name + ".py")) for name, *_ in commands})
    if resume:
        require(out.is_dir() and json.loads(marker.read_text()) == definition, "qualification_changed")
    else:
        require(not out.exists(), "evidence_exists")
        with marker.open("x", encoding="utf-8") as handle:
            json.dump(definition, handle, indent=2)
    env = os.environ.copy()
    if phase == "features":
        env["PATH"] = str(paths["lsp"]) + os.pathsep + env["PATH"]
    if phase == "client-desktop":
        env["PLAYWRIGHT_BROWSERS_PATH"] = str(paths["browsers"])
    records = []
    for name, args, directory, proof in commands:
        print("Running", name, directory.name, flush=True)
        script = SCRIPTS / (name + ".py")
        require(kimi.spec() == definition["model"] and sha(script) == definition["scripts"][name], "changed_inputs")
        status = subprocess.run([paths.get("browser_python", sys.executable), "-u", script, *args],
                                cwd=ROOT, env=env).returncode
        # A failure with sealed evidence still requires an independent report.
        require(status in (0, 1) and (directory / proof).is_file(), "incomplete_" + name)
        records.append(dict(name=name, result=status, evidence=(directory / proof).relative_to(out).as_posix(),
                            sha256=sha(directory / proof)))
    require(definition["arms"] == pairs(paths) and definition["profile"] == sha(profile)
            and definition["workflow"] == sha(Path(__file__)) and definition["model"] == kimi.spec()
            and definition == json.loads(marker.read_text())
            and all(sha(paths[k]) == v for k, v in definition["checks"].items())
            and all(sha(SCRIPTS / (k + ".py")) == v for k, v in definition["scripts"].items())
            and all(sha(out / r["evidence"]) == r["sha256"] for r in records), "changed_qualification")
    ok = all(record["result"] == 0 for record in records)
    dump(result, dict(inputs=sha(marker), finished=utc(), records=records, commands_succeeded=ok, release_eligible=False))
    return ok


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--live", action="store_true", required=True)
    parser.add_argument("--phase", required=True, choices=list(NEEDS))
    parser.add_argument("--profile", type=Path, required=True)
    parser.add_argument("--resume", action="store_true")
    args = parser.parse_args()
    raise SystemExit(int(not run(args.profile.resolve(strict=True), args.phase, args.resume)))
