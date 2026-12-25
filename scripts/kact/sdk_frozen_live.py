"""Run all SDK cases against the exact probes used in a prior identifier comparison."""
import argparse
import json
from pathlib import Path
import shutil

import kimi
import sdk_identifiers
import sdk_live as sdk
import sdk_probe_build
import sdk_usage_trace as usage
from candidate import dump
from live_cli import require
from toolchain import EXE, sha


def check(probe, prior):
    read = sdk_identifiers.read
    manifest = read(prior/"manifest.json")
    build = read(probe/"build.json")
    require(build == manifest["builds"][1] and build["sdk_runner"] == sha(Path(sdk.__file__))
            and build["builder"] == sha(Path(sdk_probe_build.__file__)), "probe_identity")
    require(build["k_sources"] == sdk.source_identity()[1] and build["target"] == sdk.TARGET,
            "candidate_identity")
    require(build["inventory"] == sha(probe/"inventory.json"), "inventory")
    for file, digest in build["drivers"].items():
        require(digest == sha(sdk.ROOT/"k/verification/sdk"/file), "driver")
    for field, file in (("probe","main.k"),("dispatch","dispatch.k")):
        require(build[field] == sha(sdk.ROOT/"k/verification/sdk"/file), field)
    binaries = {a:probe/"work"/("sdk-"+a+EXE) for a in "AB"}
    require(build["binaries"] == {a:sha(p) for a,p in binaries.items()}, "binary_identity")
    return binaries, build


def run(probe, prior, out, repeats):
    require(sdk_identifiers.audit(prior) == sdk_identifiers.read(prior/"report.json"), "prior_report")
    binaries, build = check(probe, prior)
    scripts = [Path(module.__file__) for module in (sdk, kimi, sdk.metrics, sdk.sdk_schema,
               sdk.live_features, sdk_identifiers, usage)] + [Path(__file__)]
    identity = lambda: {p.name:sha(p) for p in scripts}
    runners = identity()
    out.mkdir(mode=0o700, parents=True)
    shutil.copyfile(probe/"inventory.json", out/"inventory.json")
    dump(out/"manifest.json", dict(schema="aster.k.sdk-test.v2", build=build, runners=runners,
         live=True, cases=sdk.CASES, repeat=repeats, release_eligible=False, model=kimi.spec(),
         frozen_from=sha(prior/"report.json")))
    with usage.trace():
        ok = sdk.exercise(binaries, out, repeats)
    require(identity() == runners and check(probe, prior) == (binaries,build), "changed_during_run")
    (out/"trace.sha256").write_text(sha(Path(usage.__file__))+"\n")
    if not ok:
        raise SystemExit(1)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    for name in ("probe","prior","out"):
        p.add_argument(name,type=Path)
    p.add_argument("--repeat",type=int,choices=range(1,11),default=3)
    args = p.parse_args()
    run(args.probe.resolve(),args.prior.resolve(),args.out.resolve(),args.repeat)
