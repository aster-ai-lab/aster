"""Run a Linux agent or Windows PE under Wine in isolated Linux with real Kimi.

The Python test relay and synthetic workspace live in a disposable container.
The ACP executable runs as a separate process. No host profile is mounted.
"""
import argparse
from base64 import b64decode, b64encode
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import hashlib
import http.client
import json
from pathlib import Path, PureWindowsPath
import secrets
import select
import subprocess
import threading

from candidate import dump, output
import kimi
from live_cli import answer_digests, require
from paired_report import token_ledger, reconciled
from paired_run import exchange, now, utc
from paired_tasks import tasks, grade, fingerprint
from toolchain import ROOT, sha


IMAGE = "docker.io/library/python@sha256:632b142d1919e68b62ff253ce73cec78dc0ea7ae7809f096f50e36311ac3d0b2"
RELAY = Path(__file__).with_name("container_meter.py").resolve()
WORK = Path("/tmp/case/workspace")
AGENT = "/opt/aster-acp"
LIMIT = 2 * kimi.MAX_BYTES
WINE = ROOT / ".kact/wine64.Dockerfile"
ACCOUNT_SITES = {"codex": "chatgpt.com", "grok": "cli-chat-proxy.grok.com"}


def wine_image():
    result = subprocess.check_output(["docker", "build", "--platform", "linux/amd64", "--quiet", "-"],
                                     input=WINE.read_bytes(), timeout=900).decode("ascii").strip()
    require(result.startswith("sha256:") and len(result) == 71, "unknown_wine_image")
    return result


def guest(path, wine):
    return PureWindowsPath("Z:" + str(path)) if wine else Path(path)


def forward(meter, raw, reply):
    # A frame can only request the fixed Kimi endpoint through the host meter.
    request = b64decode(raw, validate=True)
    require(0 < len(request) <= kimi.MAX_BYTES, "request_size")
    link = http.client.HTTPConnection("127.0.0.1", meter.server_port, timeout=140)
    try:
        url = "/v1/responses" if getattr(meter, "protocol", None) == "openai-responses" else "/v1/chat/completions"
        link.request("POST", url, body=request,
                     headers={"Authorization": "Bearer " + meter.token, "Content-Type": "application/json"})
        response = link.getresponse()
        reply([response.status, response.headers.get_content_type()])
        while chunk := response.read1(65536):
            reply(b64encode(chunk).decode("ascii"))
        reply("")
    finally:
        link.close()


def serve(proc, meter, handshake=None):
    writing = threading.Lock()
    calls = {}

    def respond(index, payload):
        with writing:
            proc.stdin.write(json.dumps([index, payload]).encode() + b"\n")
            proc.stdin.flush()

    with ThreadPoolExecutor(max_workers=10) as pool:
        for _ in range(10):
            packet = proc.stdout.readline(LIMIT + 1)
            if not packet:
                break
            require(len(packet) <= LIMIT, "oversized_request")
            number, raw = json.loads(packet)
            if handshake is not None:
                require(number == -1 and not handshake and isinstance(raw, dict)
                        and set(raw) == {"alerts", "accepted"}, "unexpected_guest_request")
                handshake.update(raw)
                continue
            require(type(number) is int and 0 <= number < 10 and number not in calls, "duplicate_request")
            calls[number] = pool.submit(forward, meter, raw, lambda value, i=number: respond(i, value))
        for job in calls.values():
            job.result()


@contextmanager
def container(binary, spec, meter, task):
    account = spec.get("account")
    if account is None:
        with guest_process(binary, spec, meter, task, "none", None) as command:
            yield command
        return
    require(spec.get("compatibility") is None and account in ACCOUNT_SITES and spec["userspace"] == IMAGE,
            "unknown_account_fixture")
    # A provider hostname resolving to loopback is intentionally rejected by
    # ACP. Exercise HTTPS on an isolated TEST-NET segment with no gateway.
    name = "aster-testnet-" + secrets.token_hex(10)
    base = 8 * secrets.randbelow(32)
    subnet, ip = f"192.0.2.{base}/29", f"192.0.2.{base+2}"
    mode = "com.docker.network.bridge.gateway_mode_ipv4"
    network = subprocess.check_output(["docker", "network", "create", "--driver", "bridge", "--internal",
        "--subnet", subnet, "--opt", mode+"=isolated", name], text=True, timeout=45).strip()
    try:
        item, = json.loads(subprocess.check_output(["docker", "network", "inspect", network], timeout=30))
        require(item["Internal"] is True and item["Options"].get(mode) == "isolated" and
                item["Name"] == name and not item["Containers"] and not item["EnableIPv6"],
                "fixture_is_not_isolated")
        with guest_process(binary, spec, meter, task, network, ip) as command:
            yield command
    finally:
        subprocess.run(["docker", "network", "rm", network], stdout=subprocess.DEVNULL, check=True, timeout=45)


@contextmanager
def guest_process(binary, spec, meter, task, network, ip):
    name = "aster-acp-probe-" + secrets.token_hex(10)
    wine = spec.get("compatibility") == "wine64"
    account = spec.get("account")
    extra, arguments, model = [], [], kimi.SELECTED
    if account is not None:
        extra = ["--ip", ip, "--dns", "127.0.0.1", "--add-host", ACCOUNT_SITES[account] + ":" + ip,
                 "-e", "SSL_CERT_FILE=/tmp/case/tls/ca.pem"]
        model = account + "/" + kimi.MODEL
        arguments = [account, ip, spec.get("tls_check", "trusted")]
    agent = AGENT + (".exe" if wine else "")
    volume = ("rw,nosuid,nodev,size=1400m,uid=65534,gid=65534,mode=0700" if wine
              else "rw,nosuid,nodev,noexec,size=256m,mode=1777")
    cmd = ["docker", "run", "--rm", "-i", "--name", name, "--platform", spec["platform"],
           "--network", network, "--user", "65534:65534", "--read-only", "--cap-drop", "ALL",
           "--security-opt=no-new-privileges", "--memory=2g" if wine else "--memory=1g", "--pids-limit=224",
           "--tmpfs", "/tmp:" + volume,
           "--mount", f"type=bind,src={binary},dst={agent},readonly",
           "--mount", f"type=bind,src={RELAY},dst=/opt/relay.py,readonly",
           "-e", "HOME=/tmp/case/home", "-e", "ASTER_HOME=" + str(guest("/tmp/case/home/.aster", wine)),
           "-e", "ASTER_CONFIG=" + str(guest("/tmp/case/config.acl", wine)),
           "-e", "ASTER_STATE_HOME=" + str(guest("/tmp/case/home/state", wine)),
           "-e", "ASTER_DEFAULT_MODEL=" + model, *extra,
           spec["userspace"], "python3", "-IBu", "/opt/relay.py", *arguments]
    with subprocess.Popen(cmd, stdin=-1, stdout=-1, stderr=subprocess.DEVNULL, start_new_session=True) as proc:
        try:
            proc.stdin.write(json.dumps([meter.token, task["files"]]).encode() + b"\n")
            proc.stdin.flush()
            require(select.select([proc.stdout], [], [], 120)[0], "container_timeout")
            hello = proc.stdout.readline(1024)
            require(bool(hello), "relay_startup_failed")
            require(json.loads(hello) == ["ready", spec["binary"]], "container_identity")
            with ThreadPoolExecutor(max_workers=1) as pool:
                server = pool.submit(serve, proc, meter, spec.get("handshake"))
                try:
                    yield ["docker", "exec", "-i", "--workdir", str(WORK), name,
                           *(["/usr/lib/wine/wine64"] if wine else []), agent]
                finally:
                    proc.stdin.close()
                    try:
                        require(proc.wait(timeout=15) == 0, "fixture_changed")
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        raise
                    server.result()
        finally:
            if proc.poll() is None or proc.returncode:
                subprocess.run(["docker", "rm", "-f", name], timeout=30, capture_output=True)
                if proc.poll() is None:
                    proc.kill()


def trial(task, binary, spec):
    row = dict(task=task["id"], ok=False, utc=utc())
    try:
        with kimi.Meter() as meter:
            require(kimi.spec() == spec["model"], "changed_endpoint")
            meter.start(task)
            try:
                work = guest(WORK, spec.get("compatibility") == "wine64")
                with container(binary, spec, meter, task) as cmd:
                    require(output(*cmd, "--build-id") == spec["build_id"], "build_id_mismatch")
                    start = now()
                    with subprocess.Popen([*cmd, "--cwd", work, "--model", kimi.SELECTED],
                                          stdin=-1, stdout=-1, stderr=subprocess.DEVNULL,
                                          start_new_session=True) as agent:
                        exchange(agent, row, start, task, work, 180)
                    # wait4 observed docker exec on the host, not the guest agent.
                    require(row["exit"] == 0 and row["stop"] == "end_turn" and row["correlated"]
                            and row["extra_frames"] == 0, "acp_failure")
            finally:
                row["requests"] = meter.stop()
        calls = row["requests"]
        require(any(r.get("has_prompt") and r["stream"] for r in calls) and
                all(r["model"] == kimi.MODEL and r.get("returned_model") == kimi.MODEL and not r.get("model_changed")
                    and r.get("finish") and r.get("status") == 200 for r in calls), "provider_failure")
        row.update(grade(task, row["answer"], row["read_ok"]))
        require(row["correct"], "wrong_answer")
        row["reconciliation"] = reconciled(row)
        require(row["reconciliation"] == "match", "usage_mismatch")
        row["ok"] = True
    except Exception as error:
        label = str(error)
        row["failure"] = label if type(error) is ValueError and label.isidentifier() else type(error).__name__
    if "answer" in row:
        row.update(answer_digests(row.pop("answer")))
    for key in ("peak_rss_bytes", "cpu_ms", "cpu_system_ms", "cpu_user_ms", "voluntary_switches",
                "involuntary_switches", "block_inputs", "block_outputs"):
        row.pop(key, None)
    row["ledger"] = token_ledger(row.get("requests", []))
    return row


def portable_build(raw):
    build = json.loads(raw)
    build["k"].pop("path")
    build["original_report_sha256"] = hashlib.sha256(raw).hexdigest()
    return build


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--build", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--live", action="store_true", required=True)
    parser.add_argument("--wine", action="store_true", help="Compatibility smoke only, never native Windows evidence")
    args = parser.parse_args()
    binary = args.build.resolve(strict=True) / ("aster-acp.exe" if args.wine else "aster-acp")
    manifest = args.build / "build.json"
    build = portable_build(manifest.read_bytes())
    target = build["target"]
    targets = {"win32-x64"} if args.wine else {"linux-x64", "linux-arm64", "linux-x64-musl", "linux-arm64-musl"}
    require(target in targets and
            build["schema"] == "aster.k.transport.v1" and build["product"] == "aster-acp" and
            not binary.is_symlink() and sha(binary) == build["k"]["sha256"], "bad_container_build")
    native = output("docker", "info", "--format", "{{.Architecture}}")
    arch = "arm64" if "arm64" in target else "amd64"
    selected = [t for t in tasks() if t["id"] in ("python-02", "read_reason-03", "chinese-03")]
    require(len(selected) == 3, "changed_fixtures")
    spec = dict(schema="aster.k.linux-runtime.v1", build_id=build["k"]["build_id"], binary=sha(binary),
                build=build["original_report_sha256"], dataset=fingerprint(), tests=[t["id"] for t in selected], model=kimi.spec(),
                platform="linux/" + arch, target=target, daemon=native, userspace=IMAGE,
                translated=(native not in (("arm64", "aarch64") if arch == "arm64" else ("amd64", "x86_64"))),
                runner=sha(Path(__file__)), relay=sha(RELAY), meter=sha(Path(kimi.__file__)), release_eligible=False)
    if args.wine:
        spec.update(schema="aster.k.wine-runtime.v1", compatibility="wine64", native_windows=False,
                    recipe=sha(WINE), userspace=wine_image())
    args.out.mkdir(mode=0o700, parents=True)
    dump(args.out / "build.json", build)
    dump(args.out / "manifest.json", spec)
    rows = []
    with (args.out / "trials.jsonl").open("x") as out:
        for task in selected:
            row = trial(task, binary, spec)
            out.write(json.dumps(row, allow_nan=False) + "\n")
            out.flush()
            rows.append(row)
            print(target, row["task"], row["ok"], row.get("failure", ""), row["ledger"]["calls"], flush=True)
            if any(r.get("status") in (401, 402, 403) for r in row.get("requests", [])):
                raise RuntimeError("Authentication or quota failure retained")
    require(all(sha(p) == spec[k] for k, p in [("build", manifest), ("runner", Path(__file__)),
            ("meter", Path(kimi.__file__)), ("binary", binary), ("relay", RELAY)]), "changed_test_input")
    require(not args.wine or spec["recipe"] == sha(WINE), "changed_wine_recipe")
    passed = sum(r["ok"] for r in rows)
    dump(args.out / "report.json", dict(manifest=sha(args.out / "manifest.json"), trials=sha(args.out / "trials.jsonl"),
         passed=passed, total=len(rows), release_eligible=False,
         ledger=token_ledger(c for r in rows for c in r.get("requests", []))))
    if passed != len(rows):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
