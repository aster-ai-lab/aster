"""Comprehensive Bombadil browser E2E suite for Aster Desktop & ToWork.

Supports deterministic fixture runs (multi-run matrix) and real kimi-03/k3.2-flash
live runs via the metered loopback relay, auditing every Bombadil state trace.
"""
import argparse
import contextlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import tempfile
from urllib.parse import urlencode, urlunsplit

import bombadil
import kimi
from candidate import dump
from live_cli import identity, metered, require, stop_client, verify_child
from toolchain import ROOT, sha

SPEC_TEMPLATE = ROOT / "tests/bombadil/desktop_full.ts"


def build_spec(out: Path, cfg: dict) -> Path:
    spec = out / "desktop_full.ts"
    raw = SPEC_TEMPLATE.read_text(encoding="utf-8")
    marker = "const CFG = /*CONFIG*/"
    head, found, tail = raw.partition(marker)
    require(bool(found), "missing CFG marker in desktop_full.ts")
    _, semi, rest = tail.partition("};")
    require(bool(semi), "missing CFG terminator in desktop_full.ts")
    spec.write_text(head + marker + json.dumps(cfg, ensure_ascii=False) + ";" + rest, encoding="utf-8")
    return spec


def audit_trace(binary: Path, trace: Path, app: str, *, require_workspace: bool = True) -> dict:
    expected_brand = {"desktop": "Message Aster…", "work": "Message ToWork…"}[app]
    other_brand = "ToWork" if app == "desktop" else "Aster"
    milestones = []
    states = 0
    actions = 0
    saw_brand = False
    saw_workspace = False
    saw_file_preview = False
    saw_reload = False
    saw_restored = False
    saw_resize = False
    end = False
    with tempfile.TemporaryFile() as errors, subprocess.Popen(
            [binary, "trace", "--json", trace], stdout=subprocess.PIPE, stderr=errors,
            env=dict(os.environ, RUST_LOG="warn")) as proc:
        for row in map(json.loads, proc.stdout):
            require(not end, "unexpected record after trace end")
            if "metadata" not in row:
                require(row.get("error") == {"kind": "time_limit"}, f"bad trace end: {row}")
                end = True
                continue
            m = row["metadata"]
            require(row["index"] == states and m["violations"] == [],
                    f"{app} state {states} violations: {m['violations']}")
            states += 1
            action = m["action"]
            view = next(item["value"] for item in m["snapshots"] if item["name"] == "ui")
            require(view["failed"] is False, f"{app} client failure at state {states}")
            require(view["overflowX"] is False, f"{app} horizontal overflow at state {states}")
            if view["ready"]:
                require(other_brand not in view["brand"], f"{app} cross-brand leak: {view['brand']!r}")
                if view["brand"] == expected_brand:
                    saw_brand = True
                if "ready" not in milestones:
                    milestones.append("ready")
            if view["menu"] and "menu" not in milestones:
                milestones.append("menu")
            if view["first"] and "first" not in milestones:
                milestones.append("first")
            if view["second"] and "second" not in milestones:
                milestones.append("second")
            if view["wsOpen"]:
                saw_workspace = True
                if "workspace" not in milestones:
                    milestones.append("workspace")
            if view["filePreviewVisible"]:
                saw_file_preview = True
                if "file_preview" not in milestones:
                    milestones.append("file_preview")
            if action == "Reload":
                saw_reload = True
                if "reload" not in milestones:
                    milestones.append("reload")
            if saw_reload and view["ready"] and view["first"] and view["second"]:
                saw_restored = True
                if "restored" not in milestones:
                    milestones.append("restored")
            if saw_restored and isinstance(action, dict) and "SetViewport" in action:
                saw_resize = True
                if "resize" not in milestones:
                    milestones.append("resize")
            if action and action != "Wait" and action != {"Wait": {}}:
                actions += 1
        require(proc.wait() == 0 and errors.tell() == 0, "incomplete Bombadil trace")
    require(saw_brand, f"{app} never displayed expected brand {expected_brand!r}")
    for required in ("ready", "menu", "first", "second", "reload", "restored", "resize"):
        require(required in milestones, f"{app} missing milestone {required}; reached={milestones}")
    if require_workspace:
        require(saw_workspace, f"{app} did not open workspace drawer; reached={milestones}")
    return dict(app=app, states=states, actions=actions, milestones=milestones,
                workspace=saw_workspace, file_preview=saw_file_preview, trace_sha256=sha(trace))


def run_fixture(binary: Path, pair: Path, chrome: Path, out: Path, app: str, seq: int, seconds: int) -> dict:
    run_dir = out / f"fixture-{app}-{seq}"
    run_dir.mkdir(parents=True, mode=0o700)
    cfg = dict(
        modelMarker="fixture",
        firstPrompt="ReadProbe",
        firstReply="SignalReady42",
        secondPrompt="RecallProbe",
        secondReply="RecallReady42",
        fileName="probe.txt",
        fileToken="FIREFLY42",
        deadlineSecs=max(seconds - 5, 15),
    )
    spec = build_spec(run_dir, cfg)
    trace = run_dir / "trace.bin"
    with bombadil.fixture(pair) as (server, env, work), contextlib.ExitStack() as stack:
        env["CHROME"] = str(chrome)
        url = stack.enter_context(bombadil.served(app, env, work, server))
        cmd = [binary, "browser", "test", "--time-limit", f"{seconds}s", "--exit-on-violation",
               "--output-path", trace, "--chrome-variant", "headless-shell",
               "--width", "1380", "--height", "900", "--no-screenshots", url, spec]
        log = stack.enter_context((run_dir / "bombadil.log").open("xb"))
        proc = subprocess.Popen(cmd, env=env, cwd=work, start_new_session=True,
                                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=log)
        try:
            status = proc.wait(timeout=seconds + 60)
        finally:
            stop_client(proc)
        require(status == 0, f"fixture {app}/{seq} bombadil exit {status}")
        require(server.events == ["read", "receipt", "recall"] and server.verified,
                f"fixture {app}/{seq} events={server.events} verified={server.verified}")
    res = audit_trace(binary, trace, app)
    res.update(mode="fixture", run=seq, events=server.events, child_verified=True)
    return res


def run_live(binary: Path, pair: Path, chrome: Path, out: Path, app: str, seconds: int) -> dict:
    run_dir = out / f"live-{app}"
    run_dir.mkdir(parents=True, mode=0o700)
    code = "amber-" + secrets.token_hex(4)
    first_prompt = "Use only the read tool on probe.txt once and reply with just the token value from that file. No other tools."
    second_prompt = "Do not call any tools. Reply with only the same token value in ALL UPPERCASE."
    cfg = dict(
        modelMarker="k3.2-flash",
        firstPrompt=first_prompt,
        firstReply=code,
        secondPrompt=second_prompt,
        secondReply=code.upper(),
        fileName="probe.txt",
        fileToken=code,
        deadlineSecs=max(seconds - 10, 45),
    )
    spec = build_spec(run_dir, cfg)
    trace = run_dir / "trace.bin"
    row = dict(mode="live", app=app)
    with tempfile.TemporaryDirectory(prefix="bombadil-live-") as tmp, contextlib.ExitStack() as stack:
        root = Path(tmp).resolve()
        work, env = kimi.isolated(root)
        (work / "probe.txt").write_text(f"token={code}\n", encoding="utf-8")
        profile = Path(env["ASTER_HOME"])
        profile.mkdir(mode=0o700, exist_ok=True)
        env.update(
            PATH=os.pathsep.join([str(pair), "/usr/bin", "/bin"]),
            ASTER_HOME=str(profile / "client"),
            TOWORK_HOME=str(root / "home/.towork"),
            CHROME=str(chrome),
        )
        settings, meter = stack.enter_context(metered(root, env, row, first_prompt))
        server = type("LiveRef", (), {"agent": pair / "aster-acp", "parent": 0})()
        url = stack.enter_context(bombadil.served(app, settings, work, server))
        cmd = [binary, "browser", "test", "--time-limit", f"{seconds}s", "--exit-on-violation",
               "--output-path", trace, "--chrome-variant", "headless-shell",
               "--width", "1380", "--height", "900", "--no-screenshots", url, spec]
        log = stack.enter_context((run_dir / "bombadil.log").open("xb"))
        proc = subprocess.Popen(cmd, env=settings, cwd=work, start_new_session=True,
                                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=log)
        child_ok = False
        try:
            import time
            deadline = time.monotonic() + seconds + 60
            while proc.poll() is None and time.monotonic() < deadline:
                if not child_ok and server.parent:
                    child_ok = verify_child(server.parent, server.agent)
                time.sleep(0.25)
            status = proc.wait(timeout=30)
        finally:
            stop_client(proc)
        require(status == 0, f"live {app} bombadil exit {status}")
        require(child_ok, f"live {app} child aster-acp not verified")
    res = audit_trace(binary, trace, app)
    res.update(mode="live", model=kimi.SELECTED, child_verified=True,
               elapsed_ms=row.get("elapsed_ms"), requests=len(row.get("requests", [])),
               http_failures=row.get("http_failures", 0))
    return res


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pair", type=Path, required=True)
    parser.add_argument("--chrome", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--mode", choices=("fixture", "live", "both"), default="both")
    parser.add_argument("--apps", nargs="+", choices=("desktop", "work"), default=["desktop", "work"])
    parser.add_argument("--runs", type=int, default=2)
    parser.add_argument("--seconds", type=int, default=35)
    parser.add_argument("--live-seconds", type=int, default=75)
    args = parser.parse_args()
    binary = bombadil.install()
    pair = args.pair.resolve(strict=True)
    chrome = args.chrome.resolve(strict=True)
    out = args.out.resolve()
    out.mkdir(parents=True, mode=0o700)
    results = []
    if args.mode in ("fixture", "both"):
        for app in args.apps:
            for seq in range(args.runs):
                res = run_fixture(binary, pair, chrome, out, app, seq, args.seconds)
                print("BOMBADIL FIXTURE PASS:", res["app"], seq, res["states"], res["actions"], res["milestones"], flush=True)
                results.append(res)
    if args.mode in ("live", "both"):
        for app in args.apps:
            res = run_live(binary, pair, chrome, out, app, args.live_seconds)
            print("BOMBADIL LIVE PASS:", res["app"], res["states"], res["actions"], res["milestones"],
                  f"reqs={res['requests']} ms={res['elapsed_ms']}", flush=True)
            results.append(res)
    dump(out / "report.json", dict(
        schema="aster.bombadil.desktop-full.v1",
        pair=identity(pair / "aster"),
        host=sha(bombadil.desktop_host_path("desktop")),
        results=results,
    ))


if __name__ == "__main__":
    main()
