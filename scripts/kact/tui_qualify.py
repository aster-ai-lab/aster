"""Audit local pair evidence. Live model calls require a complete deterministic run."""
import argparse
import json
from pathlib import Path
import subprocess
import sys

from candidate import dump, source_identity
from live_cli import identity, require
from toolchain import EXE, ROOT, TARGET, sha
from tui_diff import SUITES, summarize
from tui_e2e import SUITES as INTEGRATION, TIMEOUT, audit, compare, input_files, verified_replays
from tui_e2e_inventory import inventory, replay_coverage
from tui_matrix import REQUIRED, validate_pair
import tui_perf
from tui_formal import assess


def read(path):
    return json.loads(path.read_bytes())


def check_diff(root, arms, registry, anchor):
    report = read(root / "report.json")
    require(report["pairs"] == list(arms.values()) and report["registry"] == sha(registry)
            and report["anchor"] == sha(anchor), "Wrong differential run")
    expected = {f"{lane}/{name}" for lane in ("AA", "AB") for name in SUITES
                if (lane, name) != ("AA", "switch")}
    require(set(report["checks"]) == expected, "Missing differential suites")
    for key in sorted(expected):
        lane, name = key.split("/")
        folder = root / key
        row = report["checks"][key]
        script = Path(__file__).with_name("tui_" + ("visual" if name == "turn" else name) + ".py")
        require(report["drivers"][name] == sha(script) and row["report"] == sha(folder / "report.json"),
                "Changed differential evidence")
        passed, total = summarize(folder, name, dict(A=arms["A"], B=arms[lane[1]]), registry, anchor)
        require((passed, total, passed == total and row["code"] == 0) ==
                (row["passed"], row["total"], row["ok"]), "Inconsistent differential totals")
    return report["passed"] is True and all(row["ok"] for row in report["checks"].values())


def check_e2e(root, arms, anchor, acp_anchor):
    report = read(root / "report.json")
    manifest = read(root / "manifest.json")
    require(sha(root / "manifest.json") == report["manifest"] and manifest["pairs"] == arms
            and manifest["cli_anchor"] == sha(anchor) and manifest["acp_anchor"] == sha(acp_anchor)
            and manifest["suites"] == INTEGRATION and manifest["exact"] is None
            and manifest["timeout"] == TIMEOUT and manifest["inventory"] == inventory()
            and manifest["files"] == input_files() and set(report["arms"]) == {"A", "B"},
            "Incomplete or stale E2E inputs")
    for arm, tests in report["arms"].items():
        require(set(tests) == set(INTEGRATION) and read(root / arm / "results.json") == tests,
                "Missing E2E results")
        for name, test in tests.items():
            audit(root / arm, name, test)
    replays = replay_coverage(report["arms"], verified_replays(root, arms, anchor, acp_anchor))
    require(report["provider_replays"] == replays, "Inconsistent offline provider replays")
    return (report["passed"] is True and report["all_suites"] is True and compare(report["arms"], INTEGRATION)
            and all(row["passed"] for row in replays.values()))


def check_formal(root, candidate, anchor):
    report = read(root / "report.json")
    return report == assess(root, candidate, anchor) and report["passed"] is True


def check_native(root, build_id, digest, registry):
    report = read(root / "report.json")
    actions = {name: entry["name"] for entry in registry["slash"]
               for name in (entry["name"], *entry["aliases"])}
    require(len(actions) == sum(1 + len(e["aliases"]) for e in registry["slash"]), "Duplicate slash name")
    observed = report["slash"]["observed"]
    unsupported = sorted(name for name, outcome in observed.items() if outcome == "unsupported")
    require(report["build_id"] == build_id and report["k_digest"] == digest
            and set(report["suites"]) == {"editor", "input", "queue", "headless", "usage", "prompt", "dispatch"}
            and all(n > 0 for n in report["suites"].values()) and actions
            and report["slash"]["names"] == sorted(actions) and observed.keys() == actions.keys()
            and report["slash"]["unsupported"] == unsupported
            and all(result in ("unsupported", actions[name]) for name, result in observed.items()),
            "Incomplete native coverage")
    return report["probes_passed"] is True and not unsupported


def check_matrix(root, build_id, digest):
    report = read(root / "report.json")
    require(report["k_digest"] == digest and report["required"] == list(REQUIRED)
            and [r["target"] for r in report["rows"]] == list(REQUIRED), "Unmatched platform matrix")
    return report["ok"] is True and all(r["ok"] and (r["target"] != TARGET or r["build_id"] == build_id)
                                       for r in report["rows"])


def check_perf(root, arms, anchor):
    manifest = read(root / "manifest.json")
    report = read(root / "report.json")
    require(manifest["arms"] == arms and manifest["anchor"] == sha(anchor) and manifest["stepped"]
            and manifest["pairs"] >= 30 and report["launches"] == 4 * manifest["pairs"]
            and report["manifest"] == sha(root / "manifest.json") and report["trials"] == sha(root / "trials.jsonl"),
            "Unmatched performance measurements")
    require(manifest["script"] == sha(Path(tui_perf.__file__))
            and manifest["observer_source"] == sha(ROOT / "k/verification/tui/viewport.rs")
            and manifest["fixture"] == sha(Path(tui_perf.replay.__file__))
            and manifest["delivery"] == sha(ROOT / "scripts/kact/tui_visual.py")
            and manifest["quantiles"] == {key: list(v) for key, v in tui_perf.QUANTILES.items()}
            and manifest["noise_rule"] == tui_perf.NOISE_RULE and manifest["size"] == list(tui_perf.SIZE)
            and manifest["prompt"] == tui_perf.PROMPT and manifest["flags"] == ["--fullscreen"]
            and manifest["bootstrap"]["seed"] == tui_perf.SEED
            and manifest["bootstrap"]["replicates"] == tui_perf.BOOTSTRAPS, "Stale measurement contract")
    rows = [json.loads(line) for line in (root / "trials.jsonl").read_bytes().splitlines()]
    expected = tui_perf.report(rows, manifest["pairs"])
    require(report["unchanged"] is True and all(report[k] == v for k, v in expected.items()),
            "Performance summary differs from raw measurements")
    return expected["performance_parity"] is True and not expected["failures"]


def evaluate(evidence, checks):
    gates = {}
    for name, check in checks.items():
        folder = evidence / name
        record = dict(ok=False)
        try:
            record["report"] = sha(folder / "report.json")
            record["ok"] = check(folder) is True
        except (ValueError, KeyError, TypeError, OSError, IndexError) as error:
            record["error"] = type(error).__name__
        gates[name] = record
    return gates


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("baseline", "candidate", "registry", "anchor", "acp-anchor", "evidence", "out"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--live", action="store_true")
    parser.add_argument("--helper", type=Path)
    parser.add_argument("--lsp", type=Path)
    args = parser.parse_args()
    if args.live and not args.helper:
        parser.error("--live requires --helper")
    clients = [(p / ("aster" + EXE)).resolve(strict=True) for p in (args.baseline, args.candidate)]
    arms = {key: identity(binary) for key, binary in zip("AB", clients, strict=True)}
    require(arms["A"] != arms["B"], "Expected distinct sibling pairs")
    receipt = read(clients[1].parent.parent / "cli-input.json")
    registry = read(args.registry)
    digest = receipt["k_digest"]
    stamp = arms["B"]["build_id"]
    out = args.out.resolve()
    out.mkdir(parents=True)
    gates = evaluate(args.evidence, {
        "native": lambda root: check_native(root, stamp, digest, registry),
        "diff": lambda root: check_diff(root, arms, args.registry, args.anchor),
        "e2e": lambda root: check_e2e(root, arms, args.anchor, args.acp_anchor),
        "formal": lambda root: check_formal(root, args.candidate, args.anchor),
        "perf": lambda root: check_perf(root, arms, args.anchor),
        "matrix": lambda root: check_matrix(root, stamp, digest),
    })
    current = dict(ok=False)
    gates["current_inputs"] = current
    try:
        native, _ = validate_pair(TARGET, clients[1].parent.parent, *source_identity())
        original = clients[0].parent.parent
        current["ok"] = (
            native["build_id"] == stamp and native["binaries"] == {
                "aster" + EXE: arms["B"]["client_sha256"], "aster-acp" + EXE: arms["B"]["acp_sha256"]}
            and digest == registry["k_digest"] and registry["build_id"] == arms["A"]["build_id"]
            and registry["executables"] == {"aster" + EXE: arms["A"]["client_sha256"],
                                             "aster-acp" + EXE: arms["A"]["acp_sha256"]}
            and registry["manifest_sha256"] == sha(original / "cli-input.json")
            and registry["source_list_sha256"] == sha(original / "sources.bin")
            and registry["observer_source"] == sha(ROOT / "k/verification/tui/inventory.rs")
            and registry["anchor"] == sha(args.anchor))
    except (ValueError, OSError, KeyError, TypeError) as error:
        current["error"] = type(error).__name__
    deterministic = all(gates[key]["ok"] for key in ("current_inputs", "native", "diff", "e2e", "formal"))
    result = dict(schema="aster.k.tui-qualification.v1", pairs=arms, gates=gates,
                  deterministic=deterministic, live="blocked" if not deterministic else "not_run",
                  release_eligible=False)
    if args.live and deterministic:
        command = [sys.executable, "-B", Path(__file__).with_name("tui_gates.py"), "--live", "--test",
                   args.anchor, "--helper", args.helper, "--arm", "A", clients[0], "--arm", "B", clients[1],
                   "--out", out / "live"]
        if args.lsp:
            command.extend(["--lsp", args.lsp])
        result["live"] = "passed" if subprocess.run(command, cwd=ROOT).returncode == 0 else "failed"
    dump(out / "report.json", result)
    print(json.dumps(result, indent=2))
    return 0 if all(gate["ok"] for gate in gates.values()) and result["live"] == "passed" else 1


if __name__ == "__main__":
    raise SystemExit(main())
