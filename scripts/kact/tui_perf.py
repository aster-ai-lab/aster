"""POSIX PTY diagnostic. Alternate A/A noise and A/B trials in fresh homes.

Timestamps mark PTY reads, before rendering those bytes with the existing vt100
observer. Measure the first visible Aster title, a single Z added to a visible
draft, and the first and full visible loopback response after Enter. A PTY
read may contain both response chunks. With --stepped, release the last chunk
after observing the first. Total time then includes the observer round trip.
Also time the second release to its visible response, sample process-tree
RSS at the ready and full-reply checkpoints, and collect OS wait4 counters.
Report paired mean changes and their same-block A/A controls only as
diagnostics. Neither display scanout nor sustained throughput is measured.
"""
import argparse
import hashlib
from http.server import ThreadingHTTPServer
import json
import math
import os
from pathlib import Path
import platform
import queue
import random
import select
import shutil
import statistics
import struct
import subprocess
import tempfile
import threading
import time

from candidate import dump
from paired_report import BOOTSTRAPS, distribution, percentile
from paired_run import now, ms
import replay
from toolchain import EXE, ROOT, sha

if os.name == "posix":
    import fcntl
    import termios
    from endurance import sample_rss
    from live_cli import identity, require, stop_client, verify_child
    from live_tui import build_observer
    from tui_visual import SteppedModel


SIZE = (28, 100)
PROMPT = "probeZ"
ANSWER = "".join(replay.CHUNKS).rstrip("\n")
METRICS = ("first_frame_ms", "key_ms", "reply_first_ms", "reply_full_ms", "release_to_full_ms",
           "client_rss_bytes", "tree_rss_sample_max_bytes", "wait4_maxrss_bytes", "cpu_ms")
SEED = 33
QUANTILES = {"p50": (.50, 30), "p95": (.95, 200), "p99": (.99, 1000)}
NOISE_RULE = ("Resample complete four-launch blocks. Compare the one-sided 95% upper bound on "
              "Q(B)-Q(A) to the 95th percentile of absolute A/A quantile differences.")


def schedule(count):
    for block in range(count):
        # Within an A/A pair, left and right are independent launches of A.
        for pair in (("AB", "AA") if block % 2 else ("AA", "AB")):
            for side in ((1, 0) if block % 2 else (0, 1)):
                yield dict(block=block, pair=pair, side=side, arm=pair[side])


def summarize(values):
    changes = [right - left for left, right in values]
    interval = None
    if len(values) >= 30:
        rng = random.Random(SEED)
        means = sorted(statistics.fmean(rng.choices(changes, k=len(changes))) for _ in range(BOOTSTRAPS))
        interval = [percentile(means, p) for p in (.025, .975)]
    return dict(left=distribution(x for x, _ in values), right=distribution(y for _, y in values),
                paired_delta=distribution(changes), mean_delta_ci95=interval)


def valid(row, metric):
    value = row.get(metric)
    return (type(value) in (int, float) and math.isfinite(value)
            and (value > 0 if metric.endswith("_bytes") or metric == "cpu_ms" else value >= 0))


def mean_diagnostic(slots, count, result):
    """Resample whole blocks. Never use a noisy control to excuse a raw increase."""
    blockers = []
    if count < 30:
        blockers.append("fewer_than_30_blocks")
    if any(r.get("ok") is not True for r in slots.values()):
        blockers.append("incomplete_blocks")
    if any(r.get("partial_seen") is not True or r.get("stepped") is not True for r in slots.values()):
        blockers.append("unverified_chunk_boundaries")
    if any(not valid(r, key) for r in slots.values() for key in METRICS):
        blockers.append("missing_or_invalid_metric")
    # Hash all ordered request bodies, including auxiliary calls. Matching
    # request counts alone misses changes to tools, prompts and model options.
    mismatches = []
    for block in range(count):
        group = [slots[block, pair, i] for pair in ("AA", "AB") for i in (0, 1)]
        work = {(r.get("requests"), r.get("requests_sha256")) for r in group}
        if len(work) != 1 or not group[0].get("requests_sha256") or not group[0].get("requests"):
            mismatches.append(block)
    if mismatches:
        blockers.append("unmatched_workloads")
    metrics = {}
    if not blockers:
        for key in METRICS:
            differences = []
            for block in range(count):
                differences.append(tuple(slots[block, pair, 1][key] - slots[block, pair, 0][key]
                                         for pair in ("AA", "AB")))
            adjusted = summarize(differences)
            ci = adjusted["mean_delta_ci95"]
            raw = result["AB"]["metrics"][key]["mean_delta_ci95"]
            outcome = "inconclusive"
            if min(ci[0], raw[0]) > 0:
                outcome = "increase"
            elif max(ci[1], raw[1]) <= 0:
                outcome = "nonpositive"
            metrics[key] = dict(ab_minus_aa_mean=adjusted["paired_delta"]["mean"],
                                ab_minus_aa_ci95=ci, outcome=outcome)
    outcomes = {v["outcome"] for v in metrics.values()}
    status = ("increase" if "increase" in outcomes else
              "nonpositive" if outcomes == {"nonpositive"} else "inconclusive")
    return dict(status=status, blockers=blockers, unmatched_blocks=mismatches, metrics=metrics,
                rule="Both AB and same-block AB minus AA mean 95% intervals must agree in sign. Zero margin.")


def quantile_diagnostic(slots, count, blockers):
    # Reuse the same resampled indices for all four launches and all metrics.
    levels = {name: q for name, (q, minimum) in QUANTILES.items() if count >= minimum}
    missing = sorted(QUANTILES.keys() - levels.keys())
    metrics = {}
    if not blockers and levels:
        for key in METRICS:
            columns = [[slots[i, pair, side][key] for i in range(count)]
                       for pair in ("AA", "AB") for side in (0, 1)]
            rng = random.Random(SEED)
            samples = {name: ([], []) for name in levels}
            for _ in range(BOOTSTRAPS):
                indices = rng.choices(range(count), k=count)
                ordered = [sorted(column[i] for i in indices) for column in columns]
                for name, q in levels.items():
                    left, right, baseline, candidate = (percentile(values, q) for values in ordered)
                    controls, changes = samples[name]
                    controls.append(abs(right - left))
                    changes.append(candidate - baseline)
            metrics[key] = {}
            for name, (controls, changes) in samples.items():
                noise = percentile(sorted(controls), .95)
                upper = percentile(sorted(changes), .95)
                lower = percentile(sorted(changes), .05)
                outcome = "within_noise" if upper <= noise else "increase" if lower > noise else "inconclusive"
                metrics[key][name] = dict(aa_noise=noise, ab_lower=lower, ab_upper=upper, outcome=outcome)
    return dict(rule=NOISE_RULE, missing=missing, blockers=blockers, metrics=metrics)


def report(rows, count):
    order = list(schedule(count))
    if len(rows) != len(order) or any(any(r.get(k) != v for k, v in slot.items())
                                      for r, slot in zip(rows, order, strict=True)):
        raise ValueError("incomplete or out-of-order interleaving")
    slots = {(r["block"], r["pair"], r["side"]): r for r in rows}
    result = {}
    for pair in ("AA", "AB"):
        complete = []
        for block in range(count):
            left, right = (slots[block, pair, i] for i in (0, 1))
            if left.get("ok") and right.get("ok"):
                complete.append((left, right))
        metrics = {key: summarize([(a[key], b[key]) for a, b in complete if valid(a, key) and valid(b, key)])
                   for key in METRICS}
        result[pair] = dict(complete=len(complete), missing=count - len(complete), metrics=metrics,
                            different_request_counts=sum(a["requests"] != b["requests"] for a, b in complete),
                            distinct_partial_replies=sum(row["partial_seen"] for values in complete for row in values))
    means = mean_diagnostic(slots, count, result)
    return dict(comparisons=result, launches=len(rows), failures=sum(not r.get("ok") for r in rows),
                mean_diagnostic=means, quantiles=quantile_diagnostic(slots, count, means["blockers"]),
                diagnostic_only=True, performance_parity=None, release_eligible=False,
                limitations=["One fullscreen workload. Per-metric intervals are not simultaneous confidence bounds.",
                             "No CI below 30 complete pairs, no p95 below 200 or p99 below 1000.",
                             "Two tree RSS samples can double-count shared pages or miss a peak.",
                             "wait4 CPU and maximum RSS use OS accounting for reaped processes, not summed peak RSS.",
                             "No native Windows, sustained load or display scanout measurement."])


def tree_rss(root, listing):
    children = {}
    rss = {}
    for line in listing.splitlines():
        pid, parent, kib = map(int, line.split())
        children.setdefault(parent, []).append(pid)
        rss[pid] = kib * 1024
    stack, seen = [root], set()
    while stack:
        pid = stack.pop()
        if pid in seen or rss.get(pid, 0) <= 0:
            raise ValueError("incomplete process tree RSS")
        seen.add(pid)
        stack.extend(children.get(pid, ()))
    return dict(processes=len(seen), bytes=sum(rss[p] for p in seen))


def sample_tree(pid):
    return tree_rss(pid, subprocess.check_output(["ps", "-axo", "pid=,ppid=,rss="], timeout=5))


def reap(proc, row, master):
    # Popen.wait would discard the per-child resource counters.
    for timeout in (.3, 5):
        os.write(master, b"\x03")
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            pid, status, usage = os.wait4(proc.pid, os.WNOHANG)
            if pid:
                proc.returncode = os.waitstatus_to_exitcode(status)
                row.update(wait4_maxrss_bytes=usage.ru_maxrss * (1 if platform.system() == "Darwin" else 1024),
                           cpu_user_ms=round(usage.ru_utime * 1000, 3),
                           cpu_system_ms=round(usage.ru_stime * 1000, 3),
                           cpu_ms=round((usage.ru_utime + usage.ru_stime) * 1000, 3))
                require(valid(row, "cpu_ms") and valid(row, "wait4_maxrss_bytes"), "missing wait4 counters")
                return
            time.sleep(.002)
    raise subprocess.TimeoutExpired(proc.args, 5.3)


def reader(master, packets, stop):
    """Keep draining and timestamping while the test process replays previous reads."""
    data = bytearray()
    try:
        while not stop.is_set():
            if not select.select([master], [], [], 0.05)[0]:
                continue
            packet = os.read(master, 65536)
            stamp = now()
            if not packet or len(packet) + len(data) > 4 * 1024 * 1024:
                raise ValueError("PTY ended or exceeded byte limit")
            before = len(data)
            data.extend(packet)
            for query, reply in ((b"\x1b[6n", b"\x1b[1;1R"), (b"\x1b[c", b"\x1b[?1;2c")):
                for _ in range(data.count(query, max(0, before - len(query) + 1))):
                    os.write(master, reply)
            packets.put_nowait((stamp, packet))
    except (OSError, ValueError, queue.Full):
        stop.set()


def interact(client, work, env, observer, row, master, slave, observed_chunk):
    before = termios.tcgetattr(slave)
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", *SIZE, 0, 0))
    packets = queue.Queue(maxsize=512)
    stop = threading.Event()
    pump = threading.Thread(target=reader, args=(master, packets, stop), daemon=True)
    stream = bytearray()
    start = now()
    proc = subprocess.Popen([client, "--fullscreen"], cwd=work, env=env, stdin=slave, stdout=slave,
                            stderr=slave, start_new_session=True)
    pump.start()

    def visible(needle):
        until = time.monotonic() + 15
        while time.monotonic() < until and not stop.is_set() and proc.poll() is None:
            try:
                stamp, block = packets.get(timeout=.1)
            except queue.Empty:
                continue
            stream.extend(block)
            screen = subprocess.check_output([observer, *map(str, SIZE)], input=stream, timeout=5)
            if needle in screen.decode("utf-8"):
                return stamp, screen
        raise ValueError(f"no visible checkpoint {needle!r}")

    try:
        ready, screen = visible("Aster")
        row["first_frame_ms"] = ms(start, ready)
        row["welcome"] = b"Describe your task" in screen
        require(not termios.tcgetattr(slave)[3] & termios.ECHO, "kernel echo still enabled")
        row["tree_ready"] = sample_tree(proc.pid)
        os.write(master, PROMPT[:-1].encode())
        _, draft = visible(PROMPT[:-1])
        require(PROMPT.encode() not in draft and ANSWER.encode() not in draft, "ambiguous draft")
        key = now()
        os.write(master, PROMPT[-1:].encode())
        painted, _ = visible(PROMPT)
        require(painted >= key, "premature key echo")
        row["key_ms"] = ms(key, painted)
        submitted = now()
        os.write(master, b"\r")
        first, screen = visible(replay.CHUNKS[0])
        require(first >= submitted, "unexpected pre-submit reply")
        row["partial_seen"] = ANSWER.encode() not in screen
        if observed_chunk:
            require(row["partial_seen"], "missed the first observable chunk")
            released = now()
            observed_chunk.set()
        final, screen = visible(ANSWER) if row["partial_seen"] else (first, screen)
        if observed_chunk:
            require(final >= released, "reply visible before second release")
            row["release_to_full_ms"] = ms(released, final)
        row.update(reply_first_ms=ms(submitted, first), reply_full_ms=ms(submitted, final),
                   screen_sha256=hashlib.sha256(screen).hexdigest(), observed_bytes=len(stream))
        require(PROMPT.encode() in screen, "missing submitted prompt")
        row["client_rss_bytes"] = sample_rss(proc.pid)
        require(row["client_rss_bytes"] > 0, "missing RSS sample")
        require(verify_child(proc.pid, client.with_name("aster-acp" + EXE)), "wrong companion")
        row["tree_reply"] = sample_tree(proc.pid)
        require(row["tree_reply"]["processes"] >= 2, "missing companion in RSS tree")
        row["tree_rss_sample_max_bytes"] = max(row["tree_ready"]["bytes"], row["tree_reply"]["bytes"])
        # Let the client consume its terminal response before asking it to exit.
        time.sleep(.25)
        reap(proc, row, master)
        require(proc.returncode == 0 and before == termios.tcgetattr(slave), "unclean exit")
        require(not stop.is_set(), "PTY capture interrupted")
    finally:
        stop.set()
        pump.join(timeout=1)
        stop_client(proc)
        row["exit"] = proc.returncode


def measure(client, observer, row, stepped, work):
    handler = SteppedModel if stepped else replay.Model
    row["stepped"] = stepped
    with ThreadingHTTPServer(("127.0.0.1", 0), handler) as model:
        model.requests = []
        model.observed = threading.Event() if stepped else None
        env = replay.test_environment(work, model.server_port)
        env.update(TERM="xterm-256color", COLORTERM="truecolor", LANG="en_US.UTF-8")
        master, slave = os.openpty()
        threading.Thread(target=model.serve_forever, args=(.02,), daemon=True).start()
        try:
            interact(client, work, env, observer, row, master, slave, model.observed)
        finally:
            if stepped:
                model.observed.set()
            os.close(master)
            os.close(slave)
            model.shutdown()
            row["requests"] = len(model.requests)
            payload = json.dumps(model.requests, sort_keys=True, allow_nan=False, separators=(",", ":")).encode()
            row["requests_sha256"] = hashlib.sha256(payload).hexdigest()
        streams = [r for r in model.requests if r.get("stream") is True]
        require(len(streams) == 1 and streams[0]["model"] == "gpt" and
                streams[0]["messages"][-1] == dict(role="user", content=PROMPT), "prompt not bound to one stream")
        row["ok"] = True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("baseline", "candidate", "anchor", "out"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--pairs", type=int, default=2, help="blocks, each with an A/A and A/B pair")
    parser.add_argument("--stepped", action="store_true", help="wait for the first chunk before sending the next")
    args = parser.parse_args()
    if os.name != "posix" or not 1 <= args.pairs <= 1000:
        parser.error("Requires a POSIX PTY and 1..1000 blocks")
    clients = {arm: (folder / ("aster" + EXE)).resolve(strict=True)
               for arm, folder in (("A", args.baseline), ("B", args.candidate))}
    inputs = {k: identity(v) for k, v in clients.items()}
    require(inputs["A"]["client_sha256"] != inputs["B"]["client_sha256"], "A/B needs distinct clients")
    args.out.mkdir(mode=0o700, parents=True)
    rows = []
    with tempfile.TemporaryDirectory() as tmp:
        observer = Path(tmp) / "viewport"
        build_observer(args.anchor, observer)
        dump(args.out / "manifest.json", dict(schema="aster.k.tui-perf.v2", arms=inputs, pairs=args.pairs,
             size=SIZE, platform=platform.platform(), contract=__doc__, prompt=PROMPT, flags=["--fullscreen"],
             observer=sha(observer), observer_source=sha(ROOT / "k/verification/tui/viewport.rs"),
             anchor=sha(args.anchor), script=sha(Path(__file__)), fixture=sha(Path(replay.__file__)),
             stepped=args.stepped, delivery=sha(ROOT / "scripts/kact/tui_visual.py"),
             quantiles=QUANTILES, noise_rule=NOISE_RULE,
             bootstrap=dict(unit="paired launch and same-block paired changes", seed=SEED, replicates=BOOTSTRAPS),
             release_eligible=False))
        with (args.out / "trials.jsonl").open("x", encoding="utf-8", newline="\n") as log:
            # The absolute workspace path is part of the model's system prompt.
            work = Path(tmp).resolve() / "Aster PTY"
            for row in schedule(args.pairs):
                work.mkdir()
                try:
                    measure(clients[row["arm"]], observer, row, args.stepped, work)
                except (OSError, ValueError, subprocess.SubprocessError) as error:
                    row.update(ok=False, error=str(error))
                finally:
                    shutil.rmtree(work)
                log.write(json.dumps(row, allow_nan=False) + "\n")
                log.flush()
                print(row, flush=True)
                rows.append(row)
    result = report(rows, args.pairs)
    result.update(manifest=sha(args.out / "manifest.json"), trials=sha(args.out / "trials.jsonl"),
                  unchanged=inputs == {k: identity(v) for k, v in clients.items()})
    diagnostic = result["mean_diagnostic"]
    if not result["unchanged"]:
        diagnostic["blockers"].append("changed_binaries")
        diagnostic["status"] = "inconclusive"
        diagnostic["metrics"].clear()
        result["quantiles"]["metrics"].clear()
    dump(args.out / "report.json", result)
    print(json.dumps(diagnostic))
    if result["failures"] or not result["unchanged"] or diagnostic["status"] == "increase":
        raise SystemExit(1)
    if diagnostic["status"] == "inconclusive":
        raise SystemExit(2)


if __name__ == "__main__":
    main()
