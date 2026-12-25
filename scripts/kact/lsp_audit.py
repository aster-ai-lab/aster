"""Recompute normal, delayed and obsolete-revision Kimi observations offline."""
import argparse
import hashlib
import json
from pathlib import Path
import tempfile

from feature_report import compare, require, verified, measurement
from paired_report import price_envelope, token_ledger
from toolchain import sha
import lsp_revision_fixture
import symbol_delay


def audit(root):
    build = json.loads((root/"build.json").read_bytes())["k"]
    source = hashlib.sha256(json.dumps(build["sources"], sort_keys=True).encode()).hexdigest()
    require(build["build_id"].split(":")[1] == source, "Unbound K sources")
    cases = ["code_ts_outline", "code_js_outline", "code_ts_definition", "code_ts_diagnostics"]
    groups, samples = {}, []
    cli = "typescript-language-server/lib/cli.mjs"
    for mode in ("normal", "slow", "injected"):
        folder = root/mode
        manifest, rows = verified(folder)
        require(manifest["cases"] == cases and manifest["arms"]["B"] == dict(
            build=build["build_id"], sha256=build["sha256"]), "Unexpected cases or candidate")
        identity = {k:manifest[k] for k in ("arms", "model", "suite_sha256", "meter_sha256", "sources")}
        ts = manifest["typescript"].copy()
        wrapper = ts.pop(cli)
        fixtures = {}
        if mode == "normal":
            reference, server, packages = identity, wrapper, ts
        else:
            require(reference == identity and ts == packages, "Changed environment")
            delayed = mode == "slow"
            script = symbol_delay if delayed else lsp_revision_fixture
            files = ("delay.json", "startup.log") if delayed else ("fixture.json", "trace.jsonl")
            fixtures = {name:sha(folder/name) for name in files}
            meta = json.loads((folder/files[0]).read_bytes())
            require(meta["script"] == sha(Path(script.__file__)) and meta["server"] == server
                    and wrapper == meta["wrapper"] == hashlib.sha256(script.SOURCE.encode()).hexdigest()
                    and meta["delay_ms"] == (12100 if delayed else 0), "Changed server fixture")
            if delayed:
                events = (folder/"startup.log").read_text().splitlines()
                require(set(events) == {"started", "released"} and len(rows) <= events.count("started")
                        and events.count("released") <= events.count("started"), "Invalid delay log")
            else:
                trace = [json.loads(line) for line in (folder/"trace.jsonl").read_text().splitlines()]
                require(meta["injected_version"] == -1 and len(trace) == 2 and all(
                    e["injected"] == -1 and e["count"] > 0 and e["current"] != -1 for e in trace),
                    "Missing obsolete diagnostic")
        with tempfile.TemporaryDirectory() as out:
            result = compare(folder, Path(out))
            for name in ("capabilities.json", "requests.csv", "capabilities.csv"):
                require(sha(folder/name) == sha(Path(out)/name), f"Changed {mode}/{name}")
        groups[mode] = dict(counts=result["counts"], fixtures=fixtures, seal=result["input_seal"],
                            tool_differences=result["differing_tool_multiset"],
                            cost=result["relative_price_envelope"]["upper_B_over_A"])
        samples.extend(rows)
    summary = {}
    for arm in "AB":
        selected = [r for r in samples if r["arm"] == arm]
        usage = token_ledger([call for r in selected for call in r["requests"]])
        obs = [measurement(r) for r in selected]
        summary[arm] = dict(tested=len(selected), passed=sum(r["ok"] for r in selected), usage=usage,
                            total_ms=round(sum(r["ms"] for r in obs), 3), cpu_ms=round(sum(r["cpu_ms"] for r in obs), 3),
                            peak_rss_bytes=max(r["peak_rss_bytes"] for r in obs))
    return dict(k_sources=source, model=reference["model"]["identifier"], groups=groups, arms=summary,
                cost=price_envelope(summary["A"]["usage"], summary["B"]["usage"]), release_eligible=False)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    args = parser.parse_args()
    print(json.dumps(audit(args.root), indent=2))
