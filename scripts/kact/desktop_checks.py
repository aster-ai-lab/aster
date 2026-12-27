"""Repeat and audit isolated paired-client stream, cancel and Office workflows."""
import argparse
import importlib.util
import json
import math
from pathlib import Path
import re
import sys
import traceback
from urllib.parse import urlsplit

from playwright.sync_api import sync_playwright

from bombadil import fixture, served
from candidate import dump
from desktop_office_checks import OFFICE, WORKFLOWS, office
from live_cli import identity
from quality_external import require
from toolchain import ROOT, EXE, sha

APPS = ("desktop", "work")
PERF = ROOT / "docs/evidence/code/2026-12-26-k-enterprise-quality/performance"
SUITES = ("mixed", "renderer", "office")


def load(name):
    spec = importlib.util.spec_from_file_location(name, PERF / (name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# Reuse both frozen SSE fixtures and frame probes. Measure submission before the
# first packet, and separate a pending tool's appearance from its final receipt.
MIXED, PLAIN = load("mixed"), load("renderer")
SUBMIT = """
const activity = window.activity = { gaps:0, frames:0, long:[] };
new PerformanceObserver(list => {
    for (const event of list.getEntries()) {
        if (activity.start && event.startTime >= activity.start && event.duration > 100)
            activity.long.push(event.duration);
    }
}).observe({type:'longtask'});
addEventListener('click', event => {
    if (event.target.closest('button')?.getAttribute('aria-label') !== 'Send') return;
    activity.start = performance.now();
    requestAnimationFrame(function frame() {
        const phase = window.mixed ?? window.sample;
        const now = performance.now();
        if (phase.end || phase.click) return;
        if (!phase.thought && !phase.visible) {
            const active = document.querySelector('span[role="status"] .live-tool-shine');
            if (active?.getClientRects().length && active.parentElement.querySelector('svg')) {
                activity.first ??= now;
            } else activity.gaps++;
            activity.frames++;
        }
        if (phase.readId && !activity.tool) {
            const row = document.querySelector('[data-item-id="'+CSS.escape(phase.readId)+'"]');
            if (row?.getClientRects().length && row.innerText.trim().split("\\n")[0] === "Read") {
                activity.tool = now;
            }
        }
        requestAnimationFrame(frame);
    });
}, true);
"""


def stream(browser, pair, app, mode):
    mixed = mode == "mixed"
    cancel = mode == "cancel"
    with fixture(pair) as (server, env, work), served(app, env, work, server) as addr:
        server.RequestHandlerClass = MIXED.Mixed if mixed else PLAIN.Stream
        server.verified = mixed  # The mixed fixture ANDs both child observations.
        server.cancel = cancel
        page = browser.new_page(viewport=dict(width=1280, height=820), service_workers="block")
        try:
            errors = []
            page.on("pageerror", lambda _: errors.append("page"))
            page.set_default_timeout(20000 if mixed else 45000)
            page.route("**/*", lambda r: r.continue_() if
                       urlsplit(r.request.url).netloc == urlsplit(addr).netloc else r.abort())
            page.add_init_script((MIXED if mixed else PLAIN).PROBE + SUBMIT)
            page.goto(addr, wait_until="domcontentloaded")
            page.locator("textarea[data-composer]").first.fill("MixedTrial" if mixed else "Measure streaming")
            page.get_by_role("button", name="Send", exact=True).click()
            if cancel:
                page.wait_for_function("window.sample.visible")
                page.get_by_role("button", name="Stop", exact=True).click()
                page.wait_for_function("window.sample.stopped")
            else:
                page.wait_for_function("(window.mixed ?? window.sample).end")
                page.get_by_role("button", name="Stop", exact=True).wait_for(state="hidden")
                expected = ("".join("Part%02d " % i for i in range(24)) + "EndMarker" if mixed else
                            "BeginSample " + " ".join("batch%03d" % n for n in range(48)) + " EndSample")
                marker = "EndMarker" if mixed else "EndSample"
                text = page.locator("[data-quote-source][data-find-text]").filter(has_text=marker)
                require(text.count() == 1 and text.inner_text() == expected, "incomplete or duplicate answer")
            require(not page.locator('span[role="status"] .live-tool-shine').count(), "busy after end")
            require(not errors and server.verified, "wrong companion or renderer error")
            sample = page.evaluate("({timing:window.mixed ?? window.sample, activity:window.activity})")
            return dict(sample, events=server.events)
        finally:
            page.close()


def stats(data):
    values = sorted(data)
    require(values and all(math.isfinite(t) and t >= 0 for t in values), "missing or invalid measurement")
    return dict(n=len(values), p50=values[math.ceil(len(values) * .50) - 1],
                p95=values[math.ceil(len(values) * .95) - 1],
                p99=values[math.ceil(len(values) * .99) - 1], maximum=values[-1])


def measure(rows, mode, failed):
    timings = [r["timing"] for r in rows]
    activity = [r["activity"] for r in rows]
    require(all(r["events"] == (["read", "receipt"] if mode == "mixed" else ["stream"])
                for r in rows), "unexpected provider calls")
    result = dict(first_feedback_ms=stats(a["first"] - a["start"] for a in activity),
                  long_tasks=sum(len(a["long"]) for a in activity),
                  initial_gaps=sum(a["gaps"] for a in activity))
    if any(t["long"] for t in timings) or result["long_tasks"]:
        failed.append("long_task")
    if result["initial_gaps"] or any(not a["frames"] for a in activity):
        failed.append("submission_gap")
    if mode == "mixed":
        require(all(t["thoughtRx"] <= t["thought"] <= t["toolRx"] <= t["tool"] <=
                    t["answerRx"] <= t["answer"] <= t["end"] for t in timings), "mixed order")
        if any(t["gaps"] or t["missed"] or not t["busy"] or t["steps"] < 2 or t["partial"] < 2 for t in timings):
            failed.append("mixed_gap")
        result.update(thought_ms=stats(t["thought"] - t["thoughtRx"] for t in timings),
                      tool_ms=stats(a["tool"] - t["toolRx"] for a, t in zip(activity, timings)),
                      tool_final_ms=stats(t["tool"] - t["toolRx"] for t in timings),
                      visible_ms=stats(t["answer"] - t["answerRx"] for t in timings))
        if max(result[k]["p95"] for k in ("thought_ms", "tool_ms", "tool_final_ms")) > 100:
            failed.append("slow_mixed")
    else:
        require(all(t["sent"] <= t["received"] <= t["visible"] for t in timings), "stream order")
        result.update(visible_ms=stats(t["visible"] - t["received"] for t in timings),
                      send_to_rx_ms=stats(t["received"] - t["sent"] for t in timings))
    if mode == "cancel":
        require(all("end" not in t and t["visible"] <= t["click"] <= t.get("pending", t["stopped"]) <= t["stopped"]
                    for t in timings), "late cancellation")
        result.update(pending_observed=sum("pending" in t for t in timings),
                      stop_feedback_ms=stats(t.get("pending", t["stopped"]) - t["click"] for t in timings),
                      stop_hidden_ms=stats(t["stopped"] - t["click"] for t in timings))
        slow_stop = any("pending" not in t and t["stopped"] - t["click"] > 200 for t in timings)
        if result["stop_feedback_ms"]["p95"] > 200 or slow_stop:
            failed.append("slow_stop")
    else:
        require(all(len(t["frames"]) >= 30 and t.get("changes", t.get("steps")) >= 2 for t in timings), "missing stream")
        result.update(frame_ms=stats(dt for t in timings for dt in t["frames"]),
                      dom_changes=stats(t["steps" if mode == "mixed" else "changes"] for t in timings))
        if result["frame_ms"]["p95"] > 33:
            failed.append("slow_frames")
    if result["visible_ms"]["p95"] > 100 or result["first_feedback_ms"]["p95"] > 200:
        failed.append("slow_feedback")
    return result


def plan(suite, rounds):
    for section in SUITES if suite == "all" else (suite,):
        modes = {"mixed": ("mixed",), "renderer": ("complete", "cancel"), "office": WORKFLOWS}[section]
        for n in range(1 if section == "office" else rounds):
            for app in APPS if n % 2 == 0 else APPS[::-1]:
                for mode in modes:
                    yield app, mode, n


def host_digest(app):
    return sha(ROOT / "apps" / app / "target/debug" / ("aster-client" + EXE))


def inputs(args):
    scripts = [Path(__file__), Path(__file__).with_name("desktop_office_checks.py"), OFFICE,
               Path(MIXED.__file__), Path(PLAIN.__file__), ROOT / "scripts/kact/bombadil.py", ROOT / "scripts/kact/live_cli.py"]
    return dict(pair=identity(args.pair / ("aster" + EXE)), hosts={
        app: host_digest(app) for app in APPS},
        scripts={p.name: sha(p) for p in scripts}, suite=args.suite, rounds=args.rounds, release_eligible=False)


def audit(args, initial):
    folder = args.out
    trace = folder / "samples.jsonl"
    require(trace.is_file() and not trace.is_symlink(), "no samples")
    rows = [json.loads(s) for s in trace.read_text(encoding="utf-8").splitlines()]
    require([(r["app"], r["mode"], r["round"]) for r in rows] == list(plan(args.suite, args.rounds)),
            "incomplete or duplicate trials")
    require(all(r["pair"] == initial["pair"] and r["host"] == initial["hosts"][r["app"]]
                and r["release_eligible"] is False for r in rows), "inconsistent pair or host")
    summary, failures = {}, {}
    for app, mode in dict.fromkeys((r["app"], r["mode"]) for r in rows):
        group = [r["data"] for r in rows if r["app"] == app and r["mode"] == mode]
        key = app + "/" + mode
        failed = []
        if mode in WORKFLOWS:
            data, = group
            require(data["receipts"] == 6 and data["deliveries"] == 3, "office delivery")
            if mode == "links":
                require(data["batch_rejected"] and data["draft_kept"] and data["untouched"] == 3, "batch conflict")
            else:
                require(data["compared"] and data["saved_copy"] and data["cancelled"] and data["reloaded"] and
                        data["external_sha256"] != data["copy_sha256"] and
                        all(re.fullmatch("[0-9a-f]{64}", data[k]) for k in ("external_sha256", "copy_sha256")), "disk conflict")
            summary[key] = data
        else:
            summary[key] = measure(group, mode, failed)
        if failed:
            failures[key] = failed
    report = dict(initial, trials=len(rows), summary=summary, failures=failures, samples_sha256=sha(trace))
    require(initial == inputs(args), "changed inputs")
    target = folder / "report.json"
    if args.audit:
        require(target.is_file() and not target.is_symlink() and json.loads(target.read_bytes()) == report,
                "report or inputs changed")
    else:
        dump(target, report)
    print("checked", len(rows), "samples", failures, flush=True)
    require(not failures, "client checks failed")


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--pair", type=Path, required=True)
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--suite", choices=(*SUITES, "all"), default="all")
    p.add_argument("--rounds", type=int, default=30)
    p.add_argument("--audit", action="store_true")
    args = p.parse_args()
    args.pair = args.pair.resolve(strict=True)
    args.out = args.out.resolve()
    require(__debug__ and args.out.is_relative_to(ROOT / "target") and args.rounds > 0, "invalid output or rounds")
    initial = inputs(args)
    if not args.audit:
        args.out.mkdir(parents=True, mode=0o700)
        with sync_playwright() as pw, (args.out / "samples.jsonl").open("x", encoding="utf-8") as dst:
            browser = pw.chromium.launch()
            try:
                for app, mode, n in plan(args.suite, args.rounds):
                    print(app, mode, n, flush=True)
                    data = (office(browser, args.pair, app, mode) if mode in WORKFLOWS
                            else stream(browser, args.pair, app, mode))
                    pair, host = identity(args.pair / ("aster" + EXE)), host_digest(app)
                    require(pair == initial["pair"] and host == initial["hosts"][app], "changed binaries")
                    row = dict(app=app, mode=mode, round=n, data=data, pair=pair, host=host, release_eligible=False)
                    print(json.dumps(row), file=dst, flush=True)
            finally:
                browser.close()
    audit(args, initial)


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        frames = [(Path(f.filename).name, f.lineno) for f in traceback.extract_tb(error.__traceback__)]
        # Playwright exceptions can contain local authentication fragments.
        sys.exit(f"Desktop checks failed ({type(error).__name__}, {frames})")
