"""Run the repository's ACP integration tests unmodified against pinned executables.

Cargo fixes CARGO_BIN_EXE_aster-acp at compile time. Relink *only* the test
harness with the selected path using the exact dependencies of a Cargo test
artifact. Never replace Cargo's product or register a false CLI pair.
"""
import argparse
import json
import os
import re
import signal
import subprocess
import tempfile
import time
from pathlib import Path

from candidate import dump, output
from toolchain import ROOT, EXE, sha

ACP = ROOT / "crates/code/acp"
DEFAULT = ["acp_conformance_stdio", "startup_error", "local_model_responses_stdio", "client_fs_stdio"]
PTY_SUITES = {"shipped_tui_e2e", "account_model_tui_e2e", "cursor_account_tui_e2e",
              "tui_913_hermetic", "tui_mouse_scroll_recovery_e2e"}


def reference():
    cmd = ["cargo", "test", "--no-run", "--locked", "-p", "aster-acp", "--test",
           "acp_conformance_stdio", "--message-format=json"]
    result = subprocess.run(cmd, cwd=ROOT, check=True, text=True, stdout=subprocess.PIPE)
    for line in result.stdout.splitlines():
        obj = json.loads(line)
        if obj.get("executable") and obj["target"]["name"] == "acp_conformance_stdio":
            return Path(obj["executable"])
    raise ValueError("No Cargo ACP test artifact")


def rust_options(anchor, package="aster-acp", *, dependencies=None):
    anchor = anchor.resolve(strict=True)
    root = anchor.parent.parent
    testname, suffix = anchor.stem.rsplit("-", 1)
    info = root / ".fingerprint" / (package + "-" + suffix) / ("test-integration-test-" + testname + ".json")
    core = testname == "libaster_core" and anchor.suffix == ".rlib"
    if core:
        info = root / ".fingerprint" / ("aster-core-" + suffix) / "lib-aster_core.json"
    fp = json.loads(info.read_text())
    args = ["rustc", "--test", "--edition=2021", "-C", "debuginfo=0", "-L",
            "dependency=" + str(anchor.parent)]
    if core:
        if "headless-search" not in json.loads(fp["features"]):
            raise ValueError("Moli reference requires headless-search")
        args.extend(["--extern", f"aster_core={anchor}"])
    for feature in json.loads(fp["features"]):
        args.extend(["--cfg", f'feature="{feature}"'])
    # A Cargo fingerprint records the dependency's u64 hash as little endian
    # hex. A check-only .rmeta cannot be used as a linkable test dependency.
    for _, name, _, checksum in fp["deps"]:
        if name == "build_script_build" or (dependencies is not None and name not in dependencies):
            continue
        expected = checksum.to_bytes(8, "little").hex()
        matched = []
        for dep in (root / ".fingerprint").glob(name.replace("_", "?") + "-*/lib-" + name):
            if dep.read_text().strip() != expected:
                continue
            dep_id = dep.parent.name.rsplit("-", 1)[1]
            for ext in (".rlib", ".so", ".dylib"):
                artifact = anchor.parent / f"lib{name}-{dep_id}{ext}"
                if artifact.is_file():
                    matched.append(artifact)
                    break
        if len(matched) != 1:
            raise ValueError(f"Need a single linked Cargo dependency for {name}. Rebuild the test artifact.")
        args.extend(["--extern", f"{name}={matched[0]}"])
    for lib in sorted((root / "build").glob("*/out")):
        if any(lib.glob("*.a")):
            args.extend(["-L", "native=" + str(lib)])
    return args


def link(options, name, directory, binary):
    if not re.fullmatch(r"[a-z0-9_]+", name):
        raise ValueError("Invalid integration test name")
    src = ACP / "tests" / (name + ".rs")
    target = directory / name
    env = os.environ.copy()
    version = re.search(r'^version = "([^"]+)"', (ACP / "Cargo.toml").read_text(), re.M)[1]
    build_id = subprocess.check_output([binary, "--build-id"], cwd=ROOT, text=True, timeout=30).strip()
    env.update({"CARGO_BIN_EXE_aster-acp": str(binary), "CARGO_MANIFEST_DIR": str(ACP),
                "CARGO_PKG_VERSION": version, "CARGO_PKG_NAME": "aster-acp", "ASTER_PAIR_BUILD_ID": build_id})
    with (directory / f"{name}.build.log").open("wb") as output:
        subprocess.run([*options, src, "-o", target], check=True, cwd=ROOT, env=env,
                       stdout=output, stderr=subprocess.STDOUT)
    return target


def measure(target, binary, timeout, selector=None, client=None, *, cwd=ACP, ignored=False):
    env = {k: os.environ[k] for k in ("PATH", "LANG", "TMPDIR", "TMP", "TEMP", "LC_ALL") if k in os.environ}
    env.update(ASTER_ACP_BIN=str(binary), ASTER_DISABLE_CURSOR_ACCOUNT="1", ASTER_DISABLE_GROK_ACCOUNT="1",
               ASTER_DISABLE_CODEX_ACCOUNT="1", ASTER_ACP_CONFORMANCE_REPORT=str(target.with_suffix(".md")))
    if client:
        env["ASTER_TUI_BIN"] = str(client.resolve(strict=True))
    cmd = [target, "--test-threads=1", "--color=never"]
    if ignored:
        cmd.append("--ignored")
    if selector:
        cmd.extend(["--exact", selector])
    path = target.with_suffix(".log")
    start = time.monotonic()
    with tempfile.TemporaryDirectory() as temp, path.open("wb") as output, target.with_suffix(".stderr").open("wb") as errors:
        scratch = Path(temp) / "tmp"
        scratch.mkdir()
        env.update(HOME=temp, USERPROFILE=temp, ASTER_STATE_HOME=temp, TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch))
        proc = subprocess.Popen(cmd, env=env, cwd=cwd, stdout=output, stderr=errors, start_new_session=True)
        try:
            rc = proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.wait()
            rc = 124
    return observation(path, rc, round(time.monotonic() - start, 4))


def observation(path, rc, seconds):
    """Decode the same libtest evidence during both execution and audit."""
    body = path.read_text(encoding="utf-8", errors="replace")
    lines = re.findall(r"^test (.+?) \.\.\. (ok|FAILED|ignored)", body, re.M)
    cases = dict(lines)
    result = {"seconds": seconds, "returncode": rc, "cases": cases,
              "passed": sum(x == "ok" for x in cases.values()), "failed": sum(x == "FAILED" for x in cases.values()),
              "ignored": sum(x == "ignored" for x in cases.values()), "log_sha256": sha(path)}
    if path.with_suffix(".md").exists():
        result["acp_cases"] = dict(re.findall(r"^\| .([a-z0-9-]+). \| .*? \| (pass|FAIL.*?) \|$",
                                              path.with_suffix(".md").read_text(encoding="utf-8"), re.M))
    summary = re.search(r"test result: (?:ok|FAILED)\. (\d+) passed; (\d+) failed; (\d+) ignored;", body)
    result["accounted"] = len(lines) == len(cases) and bool(summary) and tuple(map(int, summary.groups())) == (
        result["passed"], result["failed"], result["ignored"])
    result["ok"] = rc == 0 and result["accounted"] and result["passed"] > 0 and not result["failed"]
    return result


def suite_sources(name):
    root = ACP / "tests"
    files = [root / (name + ".rs")]
    for helper in (root / name, root / "support"):
        files.extend(sorted(p for p in helper.rglob("*.rs") if p.is_file()))
    return {p.relative_to(ROOT).as_posix(): sha(p) for p in files}


def client_record(client, binary):
    client = client.resolve(strict=True)
    sibling = client.with_name("aster-acp" + EXE)
    build_id = output(client, "--build-id")
    matched = (sibling.is_file() and sibling.samefile(binary)
               and build_id.startswith("aster-cli-pair-v1:") and output(binary, "--build-id") == build_id)
    return dict(path=str(client), sha256=sha(client), build_id=build_id, matched=matched)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--anchor", type=Path, help="Prebuilt Cargo test executable in target/debug/deps")
    parser.add_argument("--arm", nargs=2, metavar=("NAME", "BINARY"), action="append", required=True)
    parser.add_argument("--client", type=Path)
    parser.add_argument("--arm-client", nargs=2, metavar=("NAME", "CLIENT"), action="append", default=[],
                        help="Matched CLI for this arm. Required when shipped tests also use sibling discovery.")
    parser.add_argument("--timeout", type=int, default=180)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--select", help="Exact libtest name")
    parser.add_argument("--discard-passing-harnesses", action="store_true",
                        help="Keep suite logs, source pins and executable hashes but discard successful test binaries")
    parser.add_argument("suites", nargs="*", default=DEFAULT)
    args = parser.parse_args()
    anchor = args.anchor or reference()
    if args.output:
        out = args.output.resolve()
        out.mkdir(parents=True)
    else:
        out = Path(tempfile.mkdtemp(prefix="k-contracts-", dir=ROOT / "target"))
    print("Contract results", out, flush=True)
    options = rust_options(anchor)
    records = {"schema": "aster.k.contract-comparison.v1", "anchor_sha256": sha(anchor),
               "rustc": subprocess.check_output(["rustc", "-V"], text=True).strip(),
               "sources": {}, "arms": {}, "release_eligible": False}
    if args.client:
        args.client = args.client.resolve(strict=True)
        records["client_sha256"] = sha(args.client)
    clients = {arm: Path(path) for arm, path in args.arm_client}
    if len(clients) != len(args.arm_client) or clients.keys() - {arm for arm, _ in args.arm}:
        parser.error("Give at most one client for each declared arm")
    for arm, given in args.arm:
        if arm not in ("A", "B") or arm in records["arms"]:
            parser.error("Use --arm A <Rust binary> and/or --arm B <K binary>")
        binary = Path(given).resolve(strict=True)
        records["arms"][arm] = {"binary": str(binary), "sha256": sha(binary), "suites": {}}
        client = clients.get(arm, args.client)
        if client:
            records["arms"][arm]["client"] = client_record(client, binary)
        if PTY_SUITES.intersection(args.suites) and not records["arms"][arm].get("client", {}).get("matched"):
            parser.error(f"{arm} shipped TUI tests need a matched sibling pair (use --arm-client)")
        (out / arm).mkdir()
    if len({v["sha256"] for v in records["arms"].values()}) != len(args.arm):
        parser.error("The two arms must be different executables")
    ok = True
    for suite in args.suites:
        for arm, info in records["arms"].items():
            exe = Path(info["binary"])
            print(arm, suite, flush=True, end=" ")
            client = clients.get(arm, args.client)
            try:
                if sha(exe) != info["sha256"]:
                    raise ValueError("Agent changed during run")
                records["sources"].setdefault(suite, suite_sources(suite))
                harness = link(options, suite, out / arm, exe)
                result = measure(harness, exe, args.timeout, args.select, client)
                result["harness_sha256"] = sha(harness)
                if suite_sources(suite) != records["sources"][suite] or sha(exe) != info["sha256"] or (
                        client and client_record(client, exe) != info["client"]):
                    raise ValueError("Inputs changed during test")
                print(result["passed"], "passed", result["failed"], "failed", result["ignored"], "ignored",
                      result["seconds"], "s", flush=True)
                if args.discard_passing_harnesses and result["ok"]:
                    harness.unlink()
            except subprocess.CalledProcessError as failure:
                result = {"ok": False, "link_error": failure.returncode}
                print("link failed", flush=True)
            info["suites"][suite] = result
            ok &= result["ok"]
            dump(out / "report.json", records)
    if len(args.arm) == 2:
        for suite in args.suites:
            a, b = [records["arms"][arm]["suites"][suite] for arm in ("A", "B")]
            if a.get("cases") != b.get("cases") or a.get("acp_cases") != b.get("acp_cases"):
                ok = False
    records["passed"] = ok
    dump(out / "report.json", records)
    raise SystemExit(0 if ok else 1)


if __name__ == "__main__":
    main()
