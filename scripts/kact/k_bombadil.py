"""Run or independently audit the complete offline Bombadil matrix for one native K pair."""
import argparse
import json
from pathlib import Path
import subprocess
import sys
import tempfile

import bombadil
import k_bombadil_cli as cli
import k_bombadil_recovery as recovery
from k_bombadil_terminal import ROOT, check, scenarios, sha

HERE = Path(__file__).resolve().parent
OFFLINE = ("cli", "recovery", "slash", "terminal", "backend")


def read(path):
    return json.loads(path.read_bytes())


def run_group(name, script, pair, output, audit):
    command = [sys.executable, "-Bu", script, "--pair", pair, "--out", output]
    if audit:
        command.append("--audit")
    elif name == "terminal":
        command += ["--hold", "6", "--seconds", "35"]
    elif name == "kimi":
        command.append("--live")
    print("Auditing" if audit else "Running", name, flush=True)
    subprocess.run(command, cwd=ROOT, check=True)


def replay(group, pair, original, audit):
    # Generate fresh PTY and process receipts. Challenge data and session IDs
    # may vary, so compare validated action order rather than raw log bytes.
    dest = original/"reproduced"
    source = read(original/"report.json")
    if not audit:
        dest.mkdir(mode=0o700)
        check(group.manifest(pair) == read(original/"inputs.json"), "replay source changed")
        cli.save(dest/"inputs.json", group.manifest(pair))
        rows = []
        for n, recorded in enumerate(source["runs"], 1):
            trace = original/f"{n}.trace"
            check(sha(trace) == recorded["trace"], "replay input changed")
            with tempfile.TemporaryDirectory(dir=dest) as tmp, (dest/f"{n}.log").open("xb") as log:
                env = dict(HOME=tmp, TMPDIR=tmp, PATH="/usr/bin:/bin", LANG="C.UTF-8", RUST_LOG="warn")
                command = [group.engine(), "external", "test", "--specification", group.SPEC,
                           "--exit-on-violation", "--time-limit", "20m", "--output-path", dest/f"{n}.trace",
                           "--reproduce", trace, "--", sys.executable, "-Bu", group.DRIVER,
                           "--pair", pair, "--driver", dest/f"{n}.jsonl"]
                subprocess.run(command, cwd=ROOT, env=env, timeout=1260, check=True, stdin=subprocess.DEVNULL,
                               stdout=log, stderr=subprocess.STDOUT)
                row = group.audit_run(dest, n, env)
                check(row["order"] == recorded["order"], "wrong replay order")
                rows.append(row)
                print("Replayed", group.SPEC.name, n, row["actions"], flush=True)
        cli.save(dest/"report.json", dict(source, runs=rows))
    group.run(pair, dest, True, 1)
    rows = read(dest/"report.json")["runs"]
    check([r["order"] for r in rows] == [r["order"] for r in source["runs"]] and
          len({r["trace"] for r in rows+source["runs"]}) == 6, "incomplete or copied replay")


def three(rows, size):
    check(len(rows) == 3 and len({r["trace"] for r in rows}) == 3 and
          all(r["count"] == size > 0 for r in rows), "incomplete or repeated backend trial")
    return sum(r["count"] for r in rows)


def six(rows, replay, size, folder):
    total = three(rows, size) + three(replay, size)
    check(len({r["trace"] for r in rows+replay}) == 6, "copied replay")
    orders = [read(folder/f"{n}.json")["passed"] for n in range(3)]
    check(len({tuple(order) for order in orders}) > 1, "no variation in exploration order")
    check(orders == [read(folder/"reproduced"/f"{n}.json")["passed"] for n in range(3)],
          "different replay order")
    return total


def summarize(pair, folders, driver):
    manifest = pair.parent/"pair.json"
    meta = read(manifest)
    hashes = {name:sha(pair/name) for name in ("aster", "aster-acp")}
    check(meta["schema"] == "aster.k.tui-pair.v1" and meta["binaries"] == hashes
          and meta["input_sha256"] == sha(pair.parent/"cli-input.json"), "different candidate")
    reports = {name:read(folder/"report.json") for name, folder in folders.items()}
    for name, report in reports.items():
        if name == "backend":
            identity = report["pair"]
            check(identity["stamp"] == meta["build_id"] and identity["manifest"] == meta["input_sha256"]
                  and identity["binaries"] == hashes and report["bombadil"] == driver, "backend identity drift")
            continue
        identity = read(folders[name]/"inputs.json") if name in ("cli", "recovery") else report
        if name in ("cli", "recovery", "slash"):
            check(identity["pair"] == sha(manifest), "changed pair metadata")
        check(identity["build_id"] == meta["build_id"] and identity["binaries"] == hashes and
              identity.get("bombadil", identity.get("driver")) == driver, "different build or driver: "+name)
    summary = dict(schema="aster.k.bombadil.v1", build_id=meta["build_id"], binaries=hashes,
                   bombadil=driver, version=bombadil.VERSION, target=meta["target"],
                   manifest=sha(manifest), input_sha256=meta["input_sha256"],
                   runner=sha(Path(__file__)), release_eligible=False,
                   reports={name:sha(folder/"report.json") for name, folder in folders.items()})
    for name in ("cli", "recovery"):
        report = reports[name]
        rows = report["runs"]
        size = sum(report["groups"].values())
        check(len(rows) == len({r["order"] for r in rows}) == 3 and
              all(r["actions"] == size and r["states"] == size+1 for r in rows), "incomplete "+name)
        summary[name] = dict(rounds=3, reproductions=3, actions=size*6, states=(size+1)*6,
                             replay=sha(folders[name]/"reproduced/report.json"), groups_per_round=report["groups"])
    slash = reports["slash"]
    check(len(slash["runs"]) == len({tuple(r["test"]["order"]) for r in slash["runs"]}) == 3 and
          all(r["test"]["order"] == r["reproduced"]["order"] for r in slash["runs"]), "slash replay mismatch")
    check(len({r[k]["trace"] for r in slash["runs"] for k in ("test", "reproduced")}) == 6, "copied slash trace")
    inventory = slash["inventory"]
    summary["slash"] = dict(rounds=3, reproductions=3, local=inventory["local"], agent=inventory["agent"],
                            rejected_names=len(inventory["rejected"]),
                            positive_actions=6*(len(inventory["local"])+len(inventory["agent"])),
                            rejection_actions=6*len(inventory["rejected"]))
    terminal = reports["terminal"]
    rows = terminal["results"]
    check(terminal["rounds"] == 3 and not terminal["failures"] and
          terminal["cases"] == list(scenarios()) and [r["case"] for r in rows] == list(scenarios())*3
          and len({r["trace"] for r in rows}) == len(rows), "incomplete terminal coverage")
    summary["terminal"] = dict(rounds=3, scenarios=terminal["cases"], runs=len(rows),
                               states=sum(r["states"] for r in rows), inputs=sum(len(r["steps"]) for r in rows),
                               streams=sum(r["requests"] for r in rows))
    backend = reports["backend"]
    domains = backend["domains"]
    check(set(domains) == {"acp", "tools", "effects", "catalog", "sdk"}, "missing backend domain")
    counts = {}
    for name, domain in domains.items():
        counts[name] = six([r["test"] for r in domain["runs"]], [r["reproduce"] for r in domain["runs"]],
                           len(domain["actions"]), folders["backend"]/name)
    sdk = backend["sdk-checks"]
    size = sdk["test"]["runs"][0]["count"]
    counts["sdk-checks"] = six(sdk["test"]["runs"], sdk["reproduced"], size, folders["backend"]/"sdk-checks")
    summary["backend"] = dict(rounds=3, reproductions=3, actions=counts,
                              sdk_operations=len(sdk["test"]["operations"]),
                              refusal_only=sdk["test"]["refusal_only"], replay_only=sdk["test"]["replay_only"])
    if "kimi" in reports:
        live = reports["kimi"]
        summary["kimi"] = dict(model=live["model"], verified_answers=live["answers"],
                               streams=len(live["main"]), auxiliary=live["auxiliary"])
    return summary


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--pair", type=Path, required=True, help="bin directory from tui_pair.py")
    ap.add_argument("--out", type=Path, required=True, help="fresh directory under target for a test run")
    ap.add_argument("--audit", action="store_true", help="validate previously recorded evidence")
    ap.add_argument("--live", action="store_true", help="include the metered Kimi check (offline with --audit)")
    ap.add_argument("--backend-root", type=Path, default=ROOT, help="frozen source root when working concurrently")
    ap.add_argument("--backend-out", type=Path, help="separately recorded backend evidence under that root's target")
    args = ap.parse_args()
    pair, out = args.pair.resolve(strict=True), args.out.resolve()
    backend_root = args.backend_root.resolve(strict=True)
    check(out.is_relative_to(ROOT/"target") and out != ROOT/"target", "use an isolated output under target")
    folders = {name:out/name for name in OFFLINE}
    if args.backend_out:
        folders["backend"] = args.backend_out.resolve()
    check(folders["backend"].is_relative_to(backend_root/"target"), "backend output outside frozen root")
    if args.live:
        folders["kimi"] = out/"kimi"
    scripts = {name:HERE/("k_bombadil_"+("live" if name == "kimi" else name)+".py") for name in folders}
    frozen = backend_root/"scripts/kact/k_bombadil_backend.py"
    check(sha(frozen) == sha(scripts["backend"]), "different frozen backend driver")
    scripts["backend"] = frozen
    driver = sha(bombadil.install())
    initial = {name:sha(script) for name, script in scripts.items()}
    if not args.audit:
        out.mkdir(parents=True, mode=0o700)
        for name, folder in folders.items():
            run_group(name, scripts[name], pair, folder, False)
            if name in ("cli", "recovery"):
                replay(cli if name == "cli" else recovery, pair, folder, False)
    for name, folder in folders.items():
        run_group(name, scripts[name], pair, folder, True)
        if name in ("cli", "recovery"):
            replay(cli if name == "cli" else recovery, pair, folder, True)
    check(initial == {name:sha(script) for name, script in scripts.items()}, "driver changed during run")
    report = summarize(pair, folders, driver)
    output = out/("summary-live.json" if args.live else "summary.json")
    if output.exists():
        check(read(output) == report, "summary changed")
    else:
        with output.open("x") as stream:
            json.dump(report, stream, indent=2, ensure_ascii=False)
            stream.write("\n")
    print("PASS", output)


if __name__ == "__main__":
    main()
