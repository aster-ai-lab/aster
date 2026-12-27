"""Run an isolated RC project against the frozen stable native-test manifest."""
import argparse
import json
from pathlib import Path
import re
import subprocess

import unit
from candidate import dump, source_identity
from toolchain import ROOT, SPEC, TARGET, install, sha


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("stable", "rc", "project", "out"):
        parser.add_argument("--" + name, type=Path, required=True)
    args = parser.parse_args()
    project = args.project.resolve(strict=True)
    if not project.is_relative_to((ROOT / "target").resolve()):
        raise ValueError("Expected isolated RC project below target")
    stable = json.loads(args.stable.read_bytes())
    rc = json.loads((args.rc / "report.json").read_bytes())
    compiler = install(rc=True)
    sources, digest = source_identity()
    if (stable["schema"] != "aster.k.native-tests.v1" or stable["target"] != TARGET
            or stable["k_sources"] != digest or stable["release_eligible"] is not False
            or stable["timeout_seconds_per_test"] != unit.BUILD_AND_TEST_SECONDS
            or rc["k_sources"] != digest or rc["lane"] != "rc" or rc["release_eligible"] is not False
            or rc["compiler_version"] != SPEC["klang-rc"] or rc["compiler_sha256"] != sha(compiler)
            or rc["project_lock_sha256"] != sha(project / "k.lock")
            or sha(args.rc / "rc-project/k.kcl") != sha(project / "k.kcl")):
        raise ValueError("Different RC and stable inputs")
    files = {p.relative_to(ROOT).as_posix(): sha(p) for p in sorted((ROOT / "k/tests").rglob("*.k"))}
    tests = {"k/" + p.relative_to(project).as_posix(): sha(p) for p in sorted((project / "tests").rglob("*.k"))}
    declared = [name[2:] + "::" + function for name in files for function in
                re.findall(r"^fn (test_[a-zA-Z0-9_]+)\(", (project / name[2:]).read_text("utf-8"), re.M)]
    if not declared or tests != stable["tests"] or files != tests or declared != stable["declared"]:
        raise ValueError("Changed RC test tree")
    inputs = {project / k[2:]: h for k, h in (sources | tests | stable["probes"]).items()
              if k.startswith("k/") and k not in ("k/k.kcl", "k/k.lock")}
    inputs.update({p: sha(p) for p in (compiler, args.stable, args.rc / "report.json", project / "k.kcl",
                                      project / "k.lock", Path(__file__), Path(unit.__file__))})
    if any(sha(p) != h for p, h in inputs.items()):
        raise ValueError("RC project source drift")
    subprocess.run([compiler, "lock", "--offline", "--locked"], cwd=project, check=True)
    args.out.mkdir(parents=True)
    manifest = stable | dict(compiler=sha(compiler), lane="rc", target_lock_sha256=sha(project / "k.lock"),
                             compiler_version=rc["compiler_version"], stable_manifest=sha(args.stable),
                             proof_report=sha(args.rc / "report.json"), validator=sha(Path(unit.__file__)),
                             runner=sha(Path(__file__)))
    dump(args.out / "manifest.json", manifest)
    print("Running", len(declared), "native tests", flush=True)
    with (args.out / "tests.json").open("xb") as report:
        result = subprocess.run([compiler, "test", "tests", "--build", "--timeout", str(unit.BUILD_AND_TEST_SECONDS),
                                 "--require-tests", "--json"], cwd=project, stdout=report)
    results = json.loads((args.out / "tests.json").read_bytes())
    unit.validate(results, declared)
    result.check_returncode()
    if any(sha(p) != h for p, h in inputs.items()):
        raise ValueError("Changed RC inputs during testing")
    dump(args.out / "report.json", dict(manifest=sha(args.out / "manifest.json"), trials=sha(args.out / "tests.json"),
         passed=results["passed"], failed=results["failed"], milliseconds=results["duration_ms"],
         release_eligible=False))
    print("Compiled RC tests passed", results["passed"])


if __name__ == "__main__":
    main()
