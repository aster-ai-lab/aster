"""Exercise real paired K clients with Bombadil and a bounded loopback provider."""
import argparse
import contextlib
import json
import os
from pathlib import Path
import select
import shutil
import subprocess
import tempfile
import threading
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlencode, urlsplit, urlunsplit

from candidate import dump
from stage_cli import validate_pair
from live_cli import identity, require, stop_client, verify_child
from toolchain import CONFIG, ROOT, TARGET, sha

VERSION = "0.9.0"
SPECS = ROOT / "tests/bombadil"
APPS = ("tui", "desktop", "work")


def install():
    asset = {"darwin-arm64": "aarch64-darwin", "linux-x64": "x86_64-linux", "linux-arm64": "aarch64-linux"}
    require(TARGET in asset, "no upstream Bombadil binary for this host")
    name = "bombadil-" + asset[TARGET]
    pins = (CONFIG / f"bombadil-v{VERSION}.sha256").read_text(encoding="ascii")
    digest = dict((n, d) for d, n in (line.split() for line in pins.splitlines()))[name]
    directory = ROOT / "target/k-bombadil" / f"v{VERSION}"
    directory.mkdir(parents=True, exist_ok=True)
    binary = directory / name
    if not binary.exists():
        with tempfile.TemporaryDirectory(dir=directory) as tmp:
            download = Path(tmp) / name
            url = f"https://github.com/antithesishq/bombadil/releases/download/v{VERSION}/{name}"
            with urllib.request.urlopen(url, timeout=120) as response:
                body = response.read(32 * 1024 * 1024 + 1)
                require(len(body) <= 32 * 1024 * 1024, "oversized Bombadil binary")
                download.write_bytes(body)
            require(sha(download) == digest, "Bombadil download checksum mismatch")
            download.chmod(0o755)
            download.replace(binary)
    require(not binary.is_symlink() and sha(binary) == digest, "Bombadil cache checksum mismatch")
    version = subprocess.check_output([binary, "--version"], timeout=10).decode().strip()
    require(version == "bombadil " + VERSION, "Bombadil version mismatch")
    return binary


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        size = int(self.headers.get("Content-Length", "0"))
        if self.path != "/v1/chat/completions" or not 0 < size <= 4 * 1024 * 1024:
            self.send_error(400)
            return
        request = json.loads(self.rfile.read(size))
        messages = request.get("messages", [])
        delta, finish = dict(content="Sample"), "stop"
        if request.get("stream") and request.get("tools"):
            self.server.verified |= verify_child(self.server.parent, self.server.agent)
            last = messages[-1]
            if last["role"] == "tool" and "FIREFLY42" in str(last["content"]):
                self.server.events.append("receipt")
                delta = dict(content="SignalReady42")
            elif "RecallProbe" in str(last["content"]) and any(
                    item["role"] == "assistant" and "SignalReady42" in str(item["content"]) for item in messages):
                self.server.events.append("recall")
                delta = dict(content="RecallReady42")
            elif last["role"] == "user" and "ReadProbe" in str(last["content"]):
                self.server.events.append("read")
                delta = dict(role="assistant", tool_calls=[dict(index=0, id="call_fixture", type="function",
                    function=dict(name="read", arguments=json.dumps(dict(file_path="probe.txt"))))])
                finish = "tool_calls"
            else:
                self.server.events.append("unexpected")
        frames = [dict(delta=delta, index=0), dict(delta={}, index=0, finish_reason=finish)]
        data = ("".join("data: " + json.dumps(dict(choices=[f])) + "\n\n" for f in frames) + "data: [DONE]\n\n").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


@contextlib.contextmanager
def fixture(pair):
    temp = ROOT / ".orchestra/tmp"
    temp.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=temp) as tmp, ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
        root = Path(tmp)
        home, work = root / "home", root / "sample space"
        home.mkdir()
        work.mkdir()
        profile = home / ".aster"
        profile.mkdir()
        config = profile / "config.acl"
        config.write_text('default_model="local/fixture"\nproviders "local" { api_key="synthetic" '
                          'base_url="http://127.0.0.1:%d/v1" models "fixture" {} }\n' % server.server_port, encoding="utf-8")
        (work / "probe.txt").write_text("FIREFLY42", encoding="utf-8")
        env = dict(PATH=os.pathsep.join([str(pair), "/usr/bin", "/bin"]), HOME=str(home),
                   ASTER_HOME=str(profile / "client"), TOWORK_HOME=str(home / ".towork"),
                   ASTER_STATE_HOME=str(home / "state"), ASTER_CONFIG=str(config),
                   TMPDIR=tmp, GIT_CEILING_DIRECTORIES=tmp, TERM="xterm-256color", LANG="en_US.UTF-8", ASTER_DEFAULT_MODEL="local/fixture",
                   ASTER_DISABLE_GROK_ACCOUNT="1", ASTER_DISABLE_CODEX_ACCOUNT="1",
                   ASTER_DISABLE_CURSOR_ACCOUNT="1", ASTER_DISABLE_QUARK_ACCOUNT="1")
        server.agent = pair / "aster-acp"
        server.verified = False
        server.events = []
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            yield server, env, work
        finally:
            server.shutdown()


def desktop_host_path(app):
    if os.environ.get("ASTER_USE_RUST_HOST") == "1":
        return ROOT / "apps" / app / "target/debug" / ("aster-client.exe" if os.name == "nt" else "aster-client")
    return ROOT / "target/k-desktop-host" / ("aster-desktop-host.exe" if os.name == "nt" else "aster-desktop-host")


@contextlib.contextmanager
def served(app, env, work, server):
    host = desktop_host_path(app)
    run_env = dict(env)
    if os.environ.get("ASTER_USE_RUST_HOST") != "1":
        run_env["ASTER_WEB_ROOT"] = str(ROOT / "apps" / app / "apps/web/dist")
        run_env["ASTER_DESKTOP_PRODUCT"] = "ToWork" if app == "work" else "Aster"
        run_env["ASTER_DESKTOP_STATE"] = env["TOWORK_HOME"] if app == "work" else env["ASTER_HOME"]
        run_env["ASTER_ACP_BIN"] = str(server.agent)
    proc = subprocess.Popen([host, "serve", "--port", "0"], env=run_env, cwd=work, stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, start_new_session=True)
    server.parent = proc.pid
    try:
        require(select.select([proc.stdout], [], [], 30)[0], "host not ready")
        endpoint = urlsplit(proc.stdout.readline(8192).decode().strip())
        require(endpoint.scheme == "http" and endpoint.hostname in ("127.0.0.1", "localhost", "::1")
                and endpoint.port and endpoint.fragment and not endpoint.username, "invalid host URL")
        query = urlencode(dict(agent="aster", lang="en", project=str(work)))
        yield urlunsplit(endpoint._replace(path="/new", query=query))
    finally:
        stop_client(proc)
        proc.stdout.close()


def trial(binary, args, app, seq):
    trace = args.out / f"{app}-{seq}.bin"
    spec = SPECS / ("terminal.ts" if app == "tui" else "browser.ts")
    common = ["test", "--time-limit", str(args.seconds) + "s", "--exit-on-violation", "--output-path", trace]
    with fixture(args.pair) as (server, env, work), contextlib.ExitStack() as stack:
        if app == "tui":
            cmd = [binary, "terminal", *common, "--columns", "142", "--rows", "40", "--specification", spec,
                   "--", args.pair / "aster", "--no-alt-screen", "--model", "local/fixture", "ReadProbe"]
        else:
            env["CHROME"] = str(args.chrome)
            url = stack.enter_context(served(app, env, work, server))
            cmd = [binary, "browser", *common, "--chrome-variant", "headless-shell", "--width", "1380",
                   "--height", "900", "--no-screenshots", url, spec]
        log = stack.enter_context(trace.with_suffix(".log").open("xb"))
        proc = subprocess.Popen(cmd, env=env, cwd=work, start_new_session=True, stdin=subprocess.DEVNULL,
                                stdout=subprocess.DEVNULL, stderr=log)
        if app == "tui":
            server.parent = proc.pid
        try:
            status = proc.wait(timeout=args.seconds+60)
        finally:
            stop_client(proc)
        receipt = dict(app=app, run=seq, exit=status, events=server.events, child_verified=server.verified)
        dump(trace.with_suffix(".json"), receipt)
        return inspect(binary, trace, app, seq)


class BrowserProgress:
    expected = ["ready", "menu", "sent", "first", "followup", "second", "reload", "restored", "resize"]

    def __init__(self):
        self.reached = []
        self.typed = None
        self.submitted = None

    def observe(self, action, view):
        last = self.reached[-1] if self.reached else None
        if action == "Reload":
            require(last == "second", "reload before both replies or repeated reload")
            self.reached.append("reload")
            return
        if last == "reload":
            if view["ready"] and view["first"] and view["second"]:
                self.reached.append("restored")
            return
        if last in ("restored", "resize"):
            if last == "restored" and isinstance(action, dict) and "SetViewport" in action and view["first"] and view["second"]:
                self.reached.append("resize")
            return
        if last is None and view["ready"]:
            self.reached.append("ready")
        if isinstance(action, dict) and "TypeText" in action:
            self.typed = action["TypeText"]["text"]
            require(self.typed and self.typed == {"ready": "/", "menu": "ReadProbe", "first": "RecallProbe"}.get(last),
                    "out-of-order browser input")
        if last == "ready" and self.typed == "/" and view["menu"]:
            self.reached.append("menu")
        if isinstance(action, dict) and action.get("PressKey", {}).get("code") == 13:
            require(self.typed in ("ReadProbe", "RecallProbe"), "submission without typed prompt")
            self.submitted, self.typed = self.typed, None
        # A fast reply can share its first paint with the submitted prompt.
        # Require both painted markers and the preceding submit action.
        for prompt, request, reply in (("ReadProbe", "sent", "first"), ("RecallProbe", "followup", "second")):
            if self.submitted == prompt and view[request] and request not in self.reached:
                self.reached.append(request)
            if view[reply] and reply not in self.reached:
                require(self.reached[-1:] == [request], "reply without submitted prompt")
                self.reached.append(reply)


def inspect(binary, trace, app, seq):
    receipt = json.loads(trace.with_suffix(".json").read_bytes())
    require(receipt == dict(app=app, run=seq, exit=0, events=["read", "receipt", "recall"], child_verified=True),
            f"{app}/{seq}: missing or repeated provider step, incorrect ACP or driver failure")
    # A successful exit can mean only that time ran out. Reconstruct the ordered
    # milestones from the binary trace, including the answer after a real reload.
    terminal = app == "tui"
    browser = BrowserProgress()
    expected = ["first", "menu", "sent", "second", "resize"] if terminal else browser.expected
    reached = [] if terminal else browser.reached
    states = actions = 0
    end = False
    # A valid trace can omit the time-limit error line. The binary reader
    # warns and still exits zero if a trace lacks its mandatory END record.
    with tempfile.TemporaryFile() as errors, subprocess.Popen(
            [binary, "trace", "--json", trace], stdout=subprocess.PIPE, stderr=errors,
            env=dict(os.environ, RUST_LOG="warn")) as proc:
        for row in map(json.loads, proc.stdout):
            require(not end, "unexpected record after trace end")
            if "metadata" not in row:
                require(row.get("error") == {"kind": "time_limit"}, "bad trace end")
                end = True
                continue
            m = row["metadata"]
            require(row["index"] == states and m["violations"] == [], "invalid state or violated property")
            states += 1
            action = m["action"]
            view = next(item["value"] for item in m["snapshots"] if item["name"] == "ui")
            require(view["failed"] is False, "client failure")
            if not terminal and view["ready"]:
                require(view["brand"] == {"desktop": "Message Aster…", "work": "Message ToWork…"}[app],
                        "incorrect brand")
            if action and action != "Wait" and action != {"Wait": {}}:
                actions += 1
            if not terminal:
                browser.observe(action, view)
                continue
            view["resize"] = isinstance(action, dict) and "Resize" in action and view["first"] and view["second"]
            if len(reached) < len(expected) and view[expected[len(reached)]]:
                reached.append(expected[len(reached)])
        require(proc.wait() == 0 and errors.tell() == 0, "incomplete Bombadil trace")
    require(reached == expected, f"{app}/{seq}: did not reach {expected[len(reached):]}")
    return dict(**receipt, states=states, actions=actions, milestones=reached, trace_sha256=sha(trace))


def provenance(binary, pair, apps):
    record, digest, _ = validate_pair(pair.parent)
    client = identity(pair / "aster")
    require(record["build_id"] == client["build_id"], "wrong K companion")
    drivers = {p.name: sha(p) for p in (Path(__file__), SPECS / "terminal.ts", SPECS / "browser.ts")}
    hosts = {a: sha(desktop_host_path(a)) for a in apps if a != "tui"}
    return dict(version=VERSION, binary_sha256=sha(binary), k_sources=digest, client=client,
                drivers=drivers, hosts=hosts, release_eligible=False)


def audit(binary, folder):
    report = json.loads((folder / "report.json").read_bytes())
    require(report["schema"] == "aster.bombadil.v1" and report["runs"] >= 3, "incomplete Bombadil matrix")
    pair = (ROOT / report["pair"]).resolve(strict=True)
    require(pair.is_relative_to(ROOT / "target"), "pair must be under target")
    require(report["inputs"] == provenance(binary, pair, APPS), "changed inputs")
    rows = [inspect(binary, folder / f"{app}-{seq}.bin", app, seq)
            for app in APPS for seq in range(report["runs"])]
    require(rows == report["rows"] and len({r["trace_sha256"] for r in rows}) == len(rows),
            "changed or reused trace")
    print("Bombadil audit passed", len(rows), "traces,", sum(r["states"] for r in rows), "states")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pair", type=Path)
    parser.add_argument("--out", type=Path)
    parser.add_argument("--doctor", action="store_true")
    parser.add_argument("--audit", type=Path)
    parser.add_argument("--chrome", type=Path)
    parser.add_argument("--app", choices=(*APPS, "all"), default="all")
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--seconds", type=int, default=30)
    args = parser.parse_args()
    binary = install()
    if args.doctor:
        print(binary)
        return
    if args.audit:
        audit(binary, args.audit)
        return
    if not args.out or not args.pair or args.runs <= 0 or args.seconds <= 0:
        parser.error("provide --pair and --out with positive runs and seconds")
    args.pair = args.pair.resolve(strict=True)
    args.out = args.out.resolve()
    require(args.out.is_relative_to(ROOT / "target") and args.pair.is_relative_to(ROOT / "target"),
            "private traces and pair must stay under target")
    apps = APPS if args.app == "all" else [args.app]
    if args.app != "tui":
        if not args.chrome:
            found = list((ROOT / "target/k-dev/pw-browsers").glob("*/*/chrome-headless-shell"))
            require(len(found) == 1, "provide --chrome with a chrome-headless-shell path")
            args.chrome = found[0]
        args.chrome = args.chrome.resolve(strict=True)
    inputs = provenance(binary, args.pair, apps)
    args.out.mkdir(parents=True, mode=0o700)
    rows = []
    for app in apps:
        for seq in range(args.runs):
            row = trial(binary, args, app, seq)
            print(app, seq, row["states"], row["actions"], row["milestones"], flush=True)
            rows.append(row)
    require(inputs == provenance(binary, args.pair, apps), "inputs changed during run")
    dump(args.out / "report.json", dict(schema="aster.bombadil.v1", inputs=inputs, runs=args.runs,
                                        pair=args.pair.relative_to(ROOT).as_posix(), seconds=args.seconds, rows=rows))


if __name__ == "__main__":
    main()
