"""Matched, isolated Kimi trials of the shipped TUI and Desktop web + host."""
import argparse
import contextlib
import json
import os
from pathlib import Path
import platform

import kimi
from candidate import dump, output
from live_cli import identity, require
from paired_run import matrix, utc
from paired_tasks import fingerprint, tasks
from toolchain import sha, ROOT


def cases(wanted):
    suite = tasks()
    if wanted is None:
        return suite
    subset = [task for task in suite if task["id"] in wanted]
    require(subset and len(subset) == len(wanted), "unknown_or_duplicate_case")
    return subset


@contextlib.contextmanager
def runner(args, out):
    if args.client == "tui":
        import live_tui
        if not args.anchor and not args.observer:
            raise ValueError("Provide the Cargo test anchor or a vt100 observer built from it")
        observer = args.observer.resolve(strict=True) if args.observer else out / "viewport"
        if not args.observer and not (args.resume and observer.exists()):
            live_tui.build_observer(args.anchor, observer)
        size = args.size or [40, 146]
        require(30 <= size[0] <= 100 and 100 <= size[1] <= 300, "unsupported_terminal_size")
        yield dict(viewport=sha(observer), viewport_source=sha(ROOT / "k/verification/tui/viewport.rs"), size=size), (
            lambda path, digest, task, row: live_tui.run(observer, path, task, row, tuple(size)))
    else:
        import live_desktop
        if not args.host:
            raise ValueError("Provide the built Desktop aster-client host")
        host = args.host.resolve(strict=True)
        size = args.size or [1320, 850]
        with live_desktop.sync_playwright() as pw:
            launch_args = ["--disable-background-networking", "--disable-sync",
                           "--disable-component-update", "--no-first-run"]
            browser = pw.chromium.launch(headless=True, args=launch_args)
            chromium = browser.version
            browser.close()

            def invoke(path, digest, task, row):
                trial_browser = pw.chromium.launch(headless=True, args=launch_args)
                try:
                    live_desktop.run(trial_browser, host, path, digest, task, row, size)
                finally:
                    trial_browser.close()

            yield dict(host=sha(host), chromium=chromium, size=size, native_tauri=False), invoke


def definition(args, selected, arms, setup):
    if args.client == "tui":
        binaries = {arm: identity(p) for arm, p in arms.items()}
    else:
        binaries = {arm: dict(acp_sha256=sha(p), build_id=output(p, "--build-id")) for arm, p in arms.items()}
    require(binaries["A"]["acp_sha256"] != binaries["B"]["acp_sha256"], "identical_companions")
    names = ("client_trials.py", "paired_tasks.py", "paired_run.py", "paired_report.py", "kimi.py", "live_cli.py",
             "live_" + args.client + ".py")
    files = {name: sha(Path(__file__).with_name(name)) for name in names}
    schema = "aster.k.paired-client.v3" if args.client == "desktop" else "aster.k.paired-client.v2"
    return dict(schema=schema, model=kimi.spec(), platform=platform.platform(),
                client=args.client, setup=setup, seed=args.seed, selected=[task["id"] for task in selected],
                dataset=fingerprint(), runner=files, arms=binaries, expected_rows=2 * len(selected),
                release_eligible=False)


def schedule(selected, seed):
    for task, _, order, key in matrix(selected, 1, seed):
        for index, arm in enumerate(order):
            yield dict(task=task["id"], arm=arm, position=index, pair_key=key, category=task["category"])


def run(args):
    out = args.out.resolve()
    out.mkdir(mode=0o700, parents=True, exist_ok=args.resume)
    manifest, trials, seal = [out / name for name in ("manifest.json", "trials.jsonl", "sealed.json")]
    require(not seal.exists(), "already_sealed")
    selected = cases(args.cases)
    lookup = {t["id"]: t for t in selected}
    arms = {k: v.resolve(strict=True) for k, v in (("A", args.baseline), ("B", args.candidate))}
    plan = list(schedule(selected, args.seed))
    with runner(args, out) as (setup, invoke):
        spec = definition(args, selected, arms, setup)
        offset = 0
        if args.resume:
            require(json.loads(manifest.read_text()) == spec, "changed_manifest")
            for line in trials.read_text().splitlines():
                prior = json.loads(line)
                require(offset < len(plan) and prior.items() >= plan[offset].items(), "invalid_prefix")
                offset += 1
        else:
            dump(manifest, spec)
        with trials.open("a" if args.resume else "x", encoding="utf-8") as stream:
            for n, key in enumerate(plan[offset:], offset + 1):
                require(kimi.spec() == spec["model"], "model_changed")
                arm = key["arm"]
                row = dict(**key, utc=utc(), ok=False)
                try:
                    invoke(arms[arm], spec["arms"][arm]["acp_sha256"], lookup[row["task"]], row)
                    row["ok"] = True
                except Exception as error:
                    code = str(error)
                    row["failure"] = code if type(error) is ValueError and code.isidentifier() else type(error).__name__
                stream.write(json.dumps(row, allow_nan=False, separators=(",", ":")) + "\n")
                stream.flush()
                os.fsync(stream.fileno())
                print(n, row["task"], arm, row["ok"], row.get("failure", ""), row.get("visible_ms"),
                      len(row.get("requests", [])), flush=True)
                if any(r.get("status") in (401, 402, 403) for r in row.get("requests", [])):
                    raise RuntimeError("Authentication or quota failure retained")
        require(definition(args, selected, arms, setup) == spec, "changed_runner")
        if args.client == "tui":
            require(setup["viewport"] == sha(args.observer or out / "viewport"), "changed_observer")
        else:
            require(setup["host"] == sha(args.host), "changed_host")
    dump(seal, dict(manifest=sha(manifest), trials=sha(trials), count=len(plan), finished=utc()))
    from client_report import analyze
    report = analyze(out)
    return all(not arm["failed"] for arm in report["metrics"].values())


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--live", action="store_true", required=True)
    parser.add_argument("--client", choices=("tui", "desktop"), required=True)
    parser.add_argument("--baseline", type=Path, required=True, help="TUI executable or Desktop agent A")
    parser.add_argument("--candidate", type=Path, required=True, help="TUI executable or Desktop agent B")
    parser.add_argument("--host", type=Path)
    parser.add_argument("--anchor", type=Path, help="Cargo tui_913_real_llm integration test executable")
    parser.add_argument("--observer", type=Path)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--size", type=int, nargs=2, help="TUI rows columns or Desktop width height")
    parser.add_argument("--seed", type=int, default=20261222)
    parser.add_argument("--cases", nargs="+", help="Subset for smoke checks, default all 200")
    parser.add_argument("--resume", action="store_true", help="Keep every completed attempt including failures")
    if not run(parser.parse_args()):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
