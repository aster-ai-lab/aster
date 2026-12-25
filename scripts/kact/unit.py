"""Compile and execute the complete native K test tree from a frozen copy."""
import argparse
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

from candidate import dump, source_identity, select_modules
from toolchain import ROOT, TARGET, install, sha


# k test --build charges compilation of the linked SDK to each test.
# Keep a finite watchdog even on cold or concurrently loaded build hosts.
BUILD_AND_TEST_SECONDS = 1200


def validate(result, expected):
    rows = result["tests"]
    names = [row["name"].replace("\\", "/") for row in rows]
    if (not expected or result["ok"] is not True or result["passed"] != len(expected)
            or any(result[k] != 0 for k in ("skipped", "failed", "filtered_out"))
            or sorted(expected) != sorted(names) or any(r["status"] != "ok" for r in rows)):
        raise ValueError("Incomplete or failing compiled K tests")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    compiler = install()
    origin = ROOT / "k"
    subprocess.run([compiler, "lock", "--offline", "--locked"], cwd=origin, check=True)
    sources, digest = source_identity()
    files = {p.relative_to(ROOT).as_posix(): sha(p) for p in sorted((origin / "tests").rglob("*.k"))}
    # Preserve the package's exact lock inputs, including aster_js/.gitignore.
    probes = {p.relative_to(ROOT).as_posix(): sha(p) for p in sorted((origin / "verification").rglob("*.k"))}
    probes.update({p.relative_to(ROOT).as_posix(): sha(p) for p in sorted((origin / "packages").rglob(".gitignore"))})
    if args.output:
        out = args.output.resolve()
        out.mkdir(parents=True)
    else:
        out = Path(tempfile.mkdtemp(dir=ROOT / "target", prefix="k-unit-"))
    print("Native K test evidence", out, flush=True)
    with tempfile.TemporaryDirectory(dir=out) as temp:
        for name, checksum in (sources | files | probes).items():
            if not name.startswith("k/"):
                continue
            target = Path(temp) / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / name, target)
            if sha(target) != checksum:
                raise ValueError("Changed unit test input")
        project = Path(temp) / "k"
        lock = select_modules(compiler, project, TARGET, False)
        declared = [name[2:] + "::" + function for name in files for function in
                    re.findall(r"^fn (test_[a-zA-Z0-9_]+)\(", (Path(temp) / name).read_text("utf-8"), re.M)]
        manifest = dict(schema="aster.k.native-tests.v1", compiler=sha(compiler), target=TARGET, k_sources=digest,
                        tests=files, probes=probes, target_lock_sha256=lock, declared=declared, release_eligible=False,
                        timeout_seconds_per_test=BUILD_AND_TEST_SECONDS)
        dump(out / "manifest.json", manifest)
        with (out / "tests.json").open("xb") as report:
            subprocess.run([compiler, "test", "tests", "--build", "--timeout", str(BUILD_AND_TEST_SECONDS),
                            "--require-tests", "--json"],
                           cwd=project, check=True, stdout=report)
        results = json.loads((out / "tests.json").read_bytes())
        validate(results, declared)
        dump(out / "report.json", dict(manifest=sha(out / "manifest.json"), trials=sha(out / "tests.json"),
             passed=results["passed"], failed=results["failed"], milliseconds=results["duration_ms"],
             release_eligible=False))
        print("Compiled K tests passed", results["passed"])


if __name__ == "__main__":
    main()
