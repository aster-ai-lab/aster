"""Run the fixed loopback cases on the reference twice, then on both sibling pairs."""
import argparse
import json
from pathlib import Path
import subprocess
import sys

from candidate import dump
from live_cli import identity, require
from toolchain import ROOT, EXE, sha
from tui_help import paths

SUITES = ("visual", "turn", "followup", "cli_checks", "resume", "models", "usage", "env", "sessions",
          "session_registry", "export", "switch", "doctor", "help")


def summarize(folder, name, arms, registry, anchor=None):
    report = json.loads((folder / "report.json").read_bytes())
    require(report["release_eligible"] is False, "Not a diagnostic receipt")
    if name == "switch":
        rows = report["trials"]
        require(report["inputs"] == arms and
                [(r["order"], r["long_path"]) for r in rows] ==
                [(order, long) for long in (False, True) for order in ("AAAA", "ABAB", "BABA")],
                "Invalid crossover inputs")
        passed = sum("error" not in r and "error" not in rows[i - i % 3] and r["turns"] == 4 and r["history_messages"] == 8
                     and r["projection_sha256"] == rows[i - i % 3]["projection_sha256"]
                     for i, r in enumerate(rows))
        return passed, len(rows)
    manifest = folder / "manifest.json"
    trials = folder / "trials.jsonl"
    meta = json.loads(manifest.read_bytes())
    driver = Path(__file__).with_name("tui_" + ("visual" if name == "turn" else name) + ".py")
    require(report["manifest"] == sha(manifest) and report["trials"] == sha(trials)
            and meta["arms"] == arms and meta["script"] == sha(driver), "Unbound differential report")
    if name in ("visual", "turn", "resume"):
        require(meta["anchor"] == sha(anchor), "Changed observer anchor")
    rows = [json.loads(row) for row in trials.read_bytes().splitlines()]
    total = report["total"]
    require(type(total) is int and total > 0 and type(report["passed"]) is int and
            0 <= report["passed"] <= total, "Invalid case counts")
    if name in ("visual", "turn"):
        import tui_frames
        from tui_visual import CHECKPOINTS, RESPONSE, SIZES
        checkpoints = CHECKPOINTS + (RESPONSE if name == "turn" else [])
        require(meta["comparison"] == sha(Path(tui_frames.__file__)) and meta["source"] == sha(tui_frames.SOURCE)
                and [tuple(c) for c in meta["checkpoints"]] == checkpoints
                and [tuple(size) for size in meta["rows_columns"]] == SIZES
                and [(r["rows"], r["columns"]) for r in rows] == SIZES
                and total == len(SIZES) * len(checkpoints), "Wrong terminal scenario")
        for row in rows:
            observed = [frame["event"] for frame in row["frames"]]
            require(observed == [c[0] for c in checkpoints][:len(observed)], "Unexpected frame order")
        frames = [frame for row in rows for frame in row["frames"]]
        require(len(frames) + report["unmeasured"] == total
                and all(frame["equal"] is (frame["baseline_sha256"] == frame["candidate_sha256"])
                        for frame in frames), "Invalid frame totals")
        for frame in frames:
            left = frame.get("baseline_updates")
            right = frame.get("candidate_updates")
            require(isinstance(left, list) and isinstance(right, list) and
                    all(isinstance(d, str) and len(d) == 64 and len(bytes.fromhex(d)) == 32 for d in left + right)
                    and frame["sequence_equal"] is (bool(left) and left == right and frame["equal"]),
                    "Missing or inconsistent synchronized updates")
        require(report["checkpoint_passed"] == sum(frame["equal"] for frame in frames),
                "Invalid terminal checkpoint totals")
        measured = sum(frame["sequence_equal"] for frame in frames)
    elif name == "resume":
        require([(r["selection"], r["order"]) for r in rows] ==
                [(key, order) for key in ("uuid", "continue") for order in ("AA", "AB", "BA", "BB")]
                and total == len(rows), "Incomplete resume coverage")
        measured = sum(row["ok"] is True for row in rows)
    else:
        require(total == len(rows), "Missing test observations")
        if name == "help":
            commands = list(paths(json.loads(registry.read_bytes())["cli"]))
            require(meta["registry"] == sha(registry) and [tuple(row["command"]) for row in rows] == commands,
                    "Incomplete command inventory")
        else:
            keys = [row["case"] for row in rows]
            require(len(set(keys)) == total and ("cases" not in meta or keys == list(meta["cases"])),
                    "Incomplete or duplicate cases")
        measured = 0
        for row in rows:
            same = row["differences"] == []
            require("equal" not in row or row["equal"] is same, "Inconsistent observation")
            measured += same
    require(report["passed"] == measured, "Report and raw trial outcomes disagree")
    return measured, total


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("baseline", "candidate", "registry", "anchor", "out"):
        parser.add_argument("--" + arg, type=Path, required=True)
    args = parser.parse_args()
    pairs = [path.resolve(strict=True) for path in (args.baseline, args.candidate)]
    before = [identity(path / ("aster" + EXE)) for path in pairs]
    require(before[0] != before[1], "Expected distinct pairs")
    registry = json.loads(args.registry.read_bytes())
    require(before[0]["build_id"] == registry["build_id"] and sha(args.anchor) == registry["anchor"],
            "Wrong inventory or observer anchor")
    out = args.out.resolve()
    out.mkdir(parents=True)
    scripts = {name: Path(__file__).with_name("tui_" + ("visual" if name == "turn" else name) + ".py")
               for name in SUITES}
    pins = {file: sha(file) for file in [*scripts.values(), Path(__file__), args.registry, args.anchor]}
    result = dict(pairs=before, anchor=pins[args.anchor], registry=pins[args.registry], checks={},
                  drivers={k: pins[v] for k, v in scripts.items()}, passed=False, release_eligible=False)
    for i, lane in enumerate(("AA", "AB")):
        for name, script in scripts.items():
            if name == "switch" and lane == "AA":
                continue  # The crossover driver includes both AAAA controls.
            dest = out / lane / name
            dest.parent.mkdir(exist_ok=True)
            cmd = [sys.executable, "-B", script, "--baseline", pairs[0], "--candidate", pairs[i], "--out", dest]
            if name in ("resume", "visual", "turn"):
                cmd += ["--anchor", args.anchor]
            if name == "turn":
                cmd.append("--turn")
            if name == "help":
                cmd += ["--registry", args.registry]
            with dest.with_suffix(".log").open("xb") as log:
                code = subprocess.run(cmd, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT).returncode
            row = dict(code=code, ok=False)
            if (dest / "report.json").is_file():
                passed, count = summarize(dest, name, dict(A=before[0], B=before[i]), args.registry, args.anchor)
                row.update(passed=passed, total=count, ok=passed == count and code == 0,
                           report=sha(dest / "report.json"))
            result["checks"][lane + "/" + name] = row
            print(lane, name, row.get("passed"), "/", row.get("total"), code, flush=True)
            dump(out / "report.json", result)
    require(all(sha(file) == pin for file, pin in pins.items())
            and [identity(path / ("aster" + EXE)) for path in pairs] == before, "Differential inputs changed")
    result["passed"] = all(row["ok"] for row in result["checks"].values())
    dump(out / "report.json", result)
    return 0 if result["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
