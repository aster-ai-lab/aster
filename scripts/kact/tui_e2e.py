"""Run the original offline CLI and ACP integration tests with the selected sibling pair."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tomllib

from candidate import dump
import contracts
from live_cli import identity, require
from toolchain import EXE, ROOT, sha
import tui_e2e_inventory
from tui_e2e_inventory import ACP_SUITES, CLI, CLI_SUITES, GOAL, IGNORED, SUITES

TIMEOUT = 1200
WIRE = ("initialize-version initialize-capabilities prompt-end-turn prompt-unsupported-content "
        "subagent-cancel prompt-image prompt-unknown-session prompt-invalid-params unknown-method "
        "cancel-in-flight permission-request-shape permission-cancelled load-replays-history "
        "queue-running-identity turn-queue-order").split()


def link_cli(args, name, directory, binary):
    package = tomllib.loads((CLI / "Cargo.toml").read_text("utf-8"))["package"]
    version = package["version"]
    cargo = shutil.which("cargo")
    # The workspace test uses env!("CARGO") inside a fresh HOME without rustup.
    if shutil.which("rustup"):
        cargo = subprocess.check_output(["rustup", "which", "cargo"], cwd=ROOT, text=True).strip()
    env = dict(os.environ, CARGO=cargo, CARGO_BIN_EXE_aster=str(binary),
               CARGO_MANIFEST_DIR=str(CLI), CARGO_PKG_VERSION=version,
               CARGO_PKG_VERSION_MAJOR=version.split(".")[0], CARGO_PKG_NAME=package["name"])
    flags = [f'--edition={package["edition"]}' if arg.startswith("--edition=") else arg for arg in args]
    target = directory / (name + EXE)
    with (directory / f"{name}.build.log").open("wb") as log:
        subprocess.run([*flags, CLI / "tests" / f"{name}.rs", "-o", target],
                       env=env, cwd=ROOT, check=True, stdout=log, stderr=subprocess.STDOUT)
    return target


def selection(directory, name, exact=None):
    def listing(suffix):
        lines = (directory / (name + suffix)).read_text(encoding="utf-8").splitlines()
        cases = {line[:-6] for line in lines if line.endswith(": test")}
        require(len(lines) == len(cases), f"Invalid libtest listing for {name}")
        return cases

    cases, ignored = listing(".list"), listing(".ignored")
    require(cases - ignored and ignored <= cases and ignored == set(IGNORED.get(name, {})),
            f"Review ignored tests for {name}")
    if exact is None:
        return cases
    require(exact in cases and (exact not in ignored or exact == GOAL), "Unknown or restricted exact test")
    return {exact}


def complete(name, row, exact=None):
    cases = row.get("cases", {})
    if not row.get("ok") or not cases or not set(cases.values()) <= {"ok", "ignored"}:
        return False
    if exact is not None:
        return cases == {exact: "ok"} and (exact not in IGNORED.get(name, {}) or exact == GOAL)
    if {k for k, v in cases.items() if v == "ignored"} != set(IGNORED.get(name, {})):
        return False
    if name == "shipped_tui_e2e":
        goal = row.get("goal", {})
        return goal.get("ok") is True and goal.get("cases") == {GOAL: "ok"}
    if name == "acp_conformance_stdio":
        return row.get("acp_cases") == dict.fromkeys(WIRE, "pass")
    return True


def compare(records, names, exact=None):
    if set(records) != {"A", "B"} or not names:
        return False
    for name in names:
        a, b = [records[arm].get(name, {}) for arm in ("A", "B")]
        if not (complete(name, a, exact) and complete(name, b, exact) and a["cases"] == b["cases"]
                and a.get("acp_cases") == b.get("acp_cases")):
            return False
    return True


def audit(directory, name, row):
    expected = selection(directory, name)
    require(row["discovered"] == len(expected) and set(row["cases"]) == expected
            and row["unobserved"] == [], "Incomplete E2E observations")
    for stem, item in [(name, row)] + ([("goal_setup", row["goal"])] if name == "shipped_tui_e2e" else []):
        observed = contracts.observation(directory / (stem + ".log"), item["returncode"], item["seconds"])
        require(observed["ok"] and observed.items() <= item.items()
                and observed.get("acp_cases") == item.get("acp_cases"), "E2E evidence disagrees with log")


def run(pair, directory, suites, cli, acp, timeout, exact=None):
    directory.mkdir()
    client = pair / ("aster" + EXE)
    agent = pair / ("aster-acp" + EXE)
    before = identity(client)
    results = {}
    for name in suites:
        print(directory.name, name, "started", flush=True)
        try:
            if name in CLI_SUITES:
                test = link_cli(cli, name, directory, client)
                cwd = CLI
            else:
                test = contracts.link(acp, name, directory, agent)
                cwd = contracts.ACP
            for suffix, flags in ((".list", []), (".ignored", ["--ignored"])):
                listed = subprocess.check_output([test, "--list", "--format=terse", *flags], cwd=cwd)
                (directory / (name + suffix)).write_bytes(listed)
            expected = selection(directory, name, exact)
            result = contracts.measure(test, agent, timeout, selector=exact, client=client,
                                       cwd=cwd, ignored=exact == GOAL)
            result.update(harness=sha(test), discovered=len(expected), unobserved=sorted(expected - result["cases"].keys()))
            if name == "shipped_tui_e2e" and exact is None:
                # The historical suite schedules its two-minute deadline probe separately.
                goal = test.rename(directory / ("goal_setup" + EXE))
                extra = contracts.measure(goal, agent, timeout, selector=GOAL, client=client,
                                          cwd=cwd, ignored=True)
                result["goal"] = extra
                test = goal
            result["ok"] = set(result["cases"]) == expected and complete(name, result, exact)
            test.unlink()
            print(directory.name, name, result["passed"], "/", len(expected), "ignored", result["ignored"], flush=True)
        except subprocess.CalledProcessError as exc:
            result = dict(ok=False, harness_error=exc.returncode)
            print("harness error", flush=True)
        results[name] = result
        dump(directory / "results.json", results)
    require(before == identity(client), "Pair changed during E2E")
    return results


def verified_replays(root, arms, anchor, acp_anchor):
    import tui_cursor
    import tui_deepseek

    verified = {}
    cursor = root / "cursor"
    if (cursor / "report.json").is_file():
        tui_cursor.check(cursor, arms, anchor)
        verified.update(tui_cursor.summarize(cursor)["cases"])
    deepseek = root / "deepseek"
    if (deepseek / "report.json").is_file():
        verified[tui_deepseek.TEST] = tui_deepseek.check(deepseek, arms, acp_anchor)
    return verified


def input_files():
    files = [Path(__file__), Path(contracts.__file__), Path(tui_e2e_inventory.__file__),
             ROOT / "scripts/kact/tui_cursor.py", ROOT / "scripts/kact/tui_deepseek.py",
             ROOT / "scripts/package-aster-cli.sh", ROOT / "scripts/kact/release_cli.py",
             ROOT / "scripts/kact/quality_history.py", ROOT / "Cargo.toml", ROOT / "Cargo.lock"]
    files.extend((ROOT / "specs/031-cli-mise-replacement/contracts").glob("*.json"))
    files.extend((ROOT / "tests/fixtures/terminal").rglob("*.acl"))
    for base in (CLI, contracts.ACP):
        files.extend(p for p in (base / "tests").rglob("*") if p.is_file()
                     and p.suffix in {".rs", ".py", ".json", ".sh", ".toml", ".acl"})
        files.append(base / "Cargo.toml")
    return {p.relative_to(ROOT).as_posix(): sha(p) for p in files}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("baseline", "candidate", "anchor", "acp-anchor", "out"):
        parser.add_argument("--" + arg, type=Path, required=arg != "candidate")
    parser.add_argument("--timeout", type=int, default=TIMEOUT)
    parser.add_argument("--suite", choices=SUITES, action="append")
    parser.add_argument("--exact", help="Reproduce one named offline case in a fresh evidence directory")
    args = parser.parse_args()
    suites = args.suite or SUITES
    require(len(set(suites)) == len(suites) and args.timeout > 0, "Invalid suite selection or timeout")
    if args.exact is not None and (len(suites) != 1 or not args.exact):
        parser.error("--exact requires a case name and a single --suite")
    inventory = tui_e2e_inventory.inventory()
    pairs = {"A": args.baseline.resolve(strict=True)}
    if args.candidate:
        pairs["B"] = args.candidate.resolve(strict=True)
    fingerprints = {arm: identity(pair / ("aster" + EXE)) for arm, pair in pairs.items()}
    require(fingerprints.get("B") != fingerprints["A"], "Expected distinct E2E pairs")
    out = args.out.resolve()
    out.mkdir(parents=True)
    # A fresh HOME would make rustup proxies try to install a compiler for
    # the long-horizon oracle. Resolve the workspace toolchain before isolation.
    tools = [str(Path(sys.executable).parent)]
    if shutil.which("rustup"):
        rustc = subprocess.check_output(["rustup", "which", "rustc"], cwd=ROOT, encoding="utf-8").strip()
        tools.append(str(Path(rustc).parent))
    os.environ["PATH"] = os.pathsep.join([*tools, os.environ["PATH"]])
    cli = contracts.rust_options(args.anchor, "aster")
    acp = contracts.rust_options(args.acp_anchor)
    pins = input_files()
    dump(out / "manifest.json", dict(pairs=fingerprints, files=pins, suites=suites, timeout=args.timeout,
         inventory=inventory, exact=args.exact,
         cli_anchor=sha(args.anchor), acp_anchor=sha(args.acp_anchor)))
    full = args.exact is None and sorted(suites) == sorted(SUITES) and set(pairs) == {"A", "B"}
    if full:
        for provider, anchor in (("cursor", args.anchor), ("deepseek", args.acp_anchor)):
            script = Path(__file__).with_name(f"tui_{provider}.py")
            with (out / (provider + ".log")).open("xb") as log:
                result = subprocess.run([sys.executable, "-B", script, "--baseline", pairs["A"],
                                         "--candidate", pairs["B"], "--anchor", anchor, "--out", out / provider],
                                        cwd=ROOT, stdout=log, stderr=subprocess.STDOUT)
            print("offline", provider, result.returncode, flush=True)
    with ThreadPoolExecutor(max_workers=len(pairs)) as pool:
        jobs = {arm: pool.submit(run, pair, out / arm, suites, cli, acp, args.timeout, args.exact)
                for arm, pair in pairs.items()}
        records = {arm: job.result() for arm, job in jobs.items()}
    require(pins == input_files(), "Test sources changed")
    verified = verified_replays(out, fingerprints, args.anchor, args.acp_anchor) if full else {}
    replays = tui_e2e_inventory.replay_coverage(records, verified) if full else {}
    ok = compare(records, suites, args.exact) and all(row["passed"] for row in replays.values())
    dump(out / "report.json", dict(manifest=sha(out / "manifest.json"), arms=records, passed=ok,
         all_suites=full, provider_replays=replays, release_eligible=False))
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
