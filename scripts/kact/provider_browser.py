"""Test the keyless CDP account path against an isolated Chromium profile.

The synthetic page is intercepted before navigation. Its editor sends only
the supplied conversation to a local metering endpoint. The browser gets
neither a user profile nor provider credentials. This is not a vendor test.
"""
import argparse
import base64
import contextlib
import hashlib
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import ssl
import tempfile
import threading
import time

import kimi
from candidate import dump
from live_cli import require
import paired_report
import paired_run
import paired_tasks
import provider_wire as wire
from toolchain import sha

ALIAS = "quark/kbot"
CASES = ("python-02", "read_file-01", "read_reason-02")
PAGE = "https://kbot.quark.cn/quarkchat"
HTML = """<!doctype html><meta charset="utf-8">
<pre class="searchBarInput" contenteditable="true" style="white-space:pre-wrap"></pre>
<div class="answer-common-card"></div>
<script>
const editor = document.querySelector(".searchBarInput")
editor.addEventListener("keydown", async event => {
  if (event.key !== "Enter" || event.repeat) return
  event.preventDefault()
  const submitted = editor.innerText
  const answer = await (await fetch("/synthetic-acp", {method: "POST", body: submitted})).text()
  const box = document.createElement("div")
  box.className = "qk-markdown"
  box.style.whiteSpace = "pre-wrap"
  box.innerText = answer.slice(0, Math.floor(answer.length / 2))
  document.querySelector(".answer-common-card").appendChild(box)
  setTimeout(() => {
    box.innerText = answer
    box.classList.add("qk-markdown-complete")
  }, 275)
})
</script>"""


def project(prompt):
    start = prompt.index("\n{") + 1
    body, end = json.JSONDecoder().raw_decode(prompt, start)
    tools = []
    for item in body["tools"]:
        params = item.get("parameters", item.get("input_schema"))
        require(isinstance(params, dict), "tool_schema")
        tools.append(dict(name=item["name"], description=item["description"], input_schema=params))
    if tools:
        require("tool_calls" in prompt[end:], "no_schema_instruction")
    return wire.to_chat("anthropic", dict(model=kimi.MODEL, stream=True, system=body["system"],
                                          messages=body["messages"], tools=tools))


class IsolatedPage:
    def __init__(self, meter, row):
        self.meter = meter
        self.row = row
        self.seen = set()
        row.update(pages=0, intercepted=0, blocked=0, transforms=[], errors=[])

    def submit(self, prompt):
        try:
            self.seen.update(set(tabs(self.port)) - self.initial.keys())
            request = project(prompt)
            payload = wire.encoded(request).encode()
            client = HTTPConnection("127.0.0.1", self.meter.server_port, timeout=135)
            try:
                client.request("POST", "/v1/chat/completions", payload, {
                    "Authorization": "Bearer " + self.meter.token, "Content-Type": "application/json"})
                response = client.getresponse()
                require(response.status == 200 and response.headers.get_content_type() == "text/event-stream", "status")
                raw = response.read(kimi.MAX_BYTES + 1)
                require(len(raw) <= kimi.MAX_BYTES, "response_size")
            finally:
                client.close()
            text, calls, _ = wire.aggregate(raw)
            reply = "".join(text)
            if request.get("tools"):
                reply = wire.encoded(dict(text=reply, tool_calls=[
                    dict(name=c["name"], arguments=json.loads(c["arguments"])) for c in calls]))
            self.row["transforms"].append(dict(editor_sha256=kimi.digest(prompt.encode()),
                request_sha256=kimi.digest(payload), response_sha256=kimi.digest(raw),
                displayed_sha256=kimi.digest(reply.encode()), calls=len(calls),
                results=sum(m["role"] == "tool" for m in request["messages"])))
            return reply
        except Exception as error:
            self.row["errors"].append(type(error).__name__)
            return "Synthetic adapter rejected request"


class LocalHandler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def send(self, text, mime):
        data = text.encode()
        self.send_response(200)
        self.send_header("Content-Type", mime+"; charset=utf-8")
        self.send_header("Content-Security-Policy", "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if "https://"+self.headers.get("Host", "")+self.path != PAGE:
            self.server.site.row["blocked"] += 1
            return self.send_error(404)
        self.server.site.row["intercepted"] += 1
        self.send(HTML, "text/html")

    def do_POST(self):
        size = int(self.headers.get("Content-Length", "0"))
        if (self.path != "/synthetic-acp" or self.headers.get("Origin") != "https://kbot.quark.cn"
                or self.headers.get("Host") != "kbot.quark.cn" or not 0 < size <= 1048576):
            self.server.site.row["blocked"] += 1
            return self.send_error(403)
        self.send(self.server.site.submit(self.rfile.read(size).decode()), "text/plain")


@contextlib.contextmanager
def loopback_site(root, site):
    # The browser and the agent own independent DevTools connections. A
    # browser-context route can miss navigation on a newly created target.
    # Map the exact origin to a private server before launching Chromium.
    key, cert = root/"key.pem", root/"cert.pem"
    subprocess.run(["openssl","req","-new","-newkey","rsa:2048","-nodes","-x509","-days","1",
                    "-subj","/CN=kbot.quark.cn","-keyout",key,"-out",cert], check=True,
                   stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    key.chmod(0o600)
    spki = subprocess.check_output(["openssl","pkey","-in",key,"-pubout","-outform","der"])
    pin = base64.b64encode(hashlib.sha256(spki).digest()).decode()
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(cert, key)
    key.unlink()
    with ThreadingHTTPServer(("127.0.0.1", 0), LocalHandler) as httpd:
        httpd.site = site
        httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
        thread = threading.Thread(target=httpd.serve_forever, args=(.02,), daemon=True)
        thread.start()
        try:
            yield [f"--host-resolver-rules=MAP kbot.quark.cn 127.0.0.1:{httpd.server_port}, MAP * ~NOTFOUND",
                   "--ignore-certificate-errors-spki-list="+pin]
        finally:
            httpd.shutdown()
            thread.join(timeout=3)


def exercise(binary, root, port, task, row):
    work, env = paired_run.fixture(root, task, None)
    env.pop("ASTER_DISABLE_QUARK_ACCOUNT")
    config = root/"account.acl"
    config.write_text('default_model="quark/kbot"\nmemory { llm_extraction=false }\n')
    env.update(ASTER_CONFIG=str(config), ASTER_DEFAULT_MODEL=ALIAS,
               ASTER_QUARK_CDP_URL=f"http://127.0.0.1:{port}")
    start = paired_run.now()
    proc = subprocess.Popen([binary, "--cwd", work, "--model", ALIAS, "--import-accounts", "quark",
                             "--configured-models-only"], cwd=work, env=env, stdin=-1, stdout=-1,
                            stderr=subprocess.DEVNULL, start_new_session=True)
    peer = paired_run.Wire(proc, row, 150)
    try:
        init, _ = peer.call("initialize", dict(protocolVersion=1, clientCapabilities={}))
        require(init["_meta"]["modelState"]["currentModelId"] == ALIAS, "account_import")
        opened, _ = peer.call("session/new", dict(cwd=str(work), mcpServers=[], _meta={"aster/modelId": ALIAS}))
        peer.session = opened["sessionId"]
        row["selected_transport"] = opened["models"]["currentModelId"]
        require(row["selected_transport"] == ALIAS, "wrong_transport")
        result, _ = peer.call("session/prompt", dict(sessionId=peer.session, _meta={"promptId": task["id"]},
                              prompt=[dict(type="text", text=task["prompt"])]))
        row.update(stop=result["stopReason"], correlated=result.get("_meta", {}).get("promptId") == task["id"])
        answer = "".join(peer.text)
        row.update(paired_tasks.grade(task, answer, row["read_ok"]), answer_sha256=kimi.digest(answer.encode()))
    except Exception as error:
        row["failure"] = type(error).__name__
    finally:
        paired_run.finish(proc, row, 15)
        peer.reader.join(timeout=3)
        proc.stdout.close()
        row["wall_ms"] = paired_run.ms(start)
        row["tools"] = [{k: t[k] for k in ("kind", "status")} for t in row["tools"]]


def tabs(port):
    client = HTTPConnection("127.0.0.1", port, timeout=3)
    try:
        client.request("GET", "/json/list")
        return {p["id"]:p["url"] for p in json.loads(client.getresponse().read(1048576)) if p["type"] == "page"}
    finally:
        client.close()


@contextlib.contextmanager
def isolated_shell(shell, root, args):
    profile = root/"browser"
    env = {k:os.environ[k] for k in ("PATH", "SystemRoot", "WINDIR") if k in os.environ}
    env.update(HOME=str(root), USERPROFILE=str(root), XDG_CONFIG_HOME=str(root), XDG_CACHE_HOME=str(root))
    proc = subprocess.Popen([shell, "--user-data-dir="+str(profile), "--remote-debugging-port=0",
        "--remote-debugging-address=127.0.0.1", "--disable-background-networking", "--no-proxy-server",
        "--disable-quic", "--disable-sync", "--no-first-run", *args, "about:blank"], env=env,
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    try:
        address = profile/"DevToolsActivePort"
        end = time.monotonic()+10
        while not address.exists() and proc.poll() is None and time.monotonic() < end:
            time.sleep(.025)
        port = int(address.read_text().splitlines()[0])
        require(0 < port <= 65535, "bad_devtools_port")
        yield port
    finally:
        if proc.poll() is None:
            proc.terminate()
        try:
            proc.wait(timeout=6)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=5)


def trial(browser, binary, task, arm, order, *, factory=kimi.Meter):
    row = dict(arm=arm, task=task["id"], order=order, utc=paired_run.utc(), passed=False)
    meter = factory(request_limit=8)
    site = IsolatedPage(meter, row)
    with tempfile.TemporaryDirectory(prefix="k-test-cdp-") as temp, loopback_site(Path(temp), site) as args:
        root = Path(temp).resolve()
        with isolated_shell(browser, root, args) as port:
            site.port = port
            site.initial = tabs(port)
            require(list(site.initial.values()) == ["about:blank"], "unisolated_browser")
            meter.start(task)
            try:
                exercise(binary, root, port, task, row)
                end = time.monotonic()+4
                while time.monotonic() < end and tabs(port) != site.initial:
                    time.sleep(.05)
                row.update(closed=tabs(port) == site.initial, pages=len(site.seen))
            finally:
                row["requests"] = meter.stop()
    records = row["requests"]
    confirmed = bool(records) and all(r.get("status") == 200 and r.get("model") == kimi.MODEL
        and r.get("returned_model") == kimi.MODEL and not r.get("model_changed") and not r.get("error")
        and r.get("sent_finish") is True and r.get("response_sha256")
        and r.get("finish") and "input_tokens" in r and "output_tokens" in r for r in records)
    bound = (len(records) == len(row["transforms"]) == row["pages"] == row["intercepted"]
             and all(a.get("request_sha256") == b["request_sha256"] and
                     a.get("response_sha256") == b["response_sha256"] for a, b in zip(records, row["transforms"])))
    if task["files"]:
        bound = bound and any(x["calls"] for x in row["transforms"]) and any(x["results"] for x in row["transforms"])
    row.update(confirmed=bool(confirmed), matched=bound)
    row["passed"] = bool(confirmed and bound and row["closed"] and row.get("correct") and row.get("correlated")
                         and row.get("stop") == "end_turn" and row["exit"] == 0 and not row["approvals"]
                         and not row["errors"] and not row.get("failure") and any(r.get("has_prompt") for r in records))
    return row


def compare(baseline, candidate, browser, out):
    browser = browser.resolve(strict=True)
    arms = dict(A=baseline.resolve(strict=True), B=candidate.resolve(strict=True))
    cases = {t["id"]: t for t in paired_tasks.tasks() if t["id"] in CASES}
    require(len(cases) == len(CASES) and browser.is_file(), "missing_inputs")
    out.mkdir(mode=0o700, parents=True, exist_ok=False)
    def inputs():
        return dict(schema="aster.k.browser-account.v1", vendor_verified=False, model=kimi.spec(), alias=ALIAS,
                    tasks=CASES, tasks_sha256=kimi.digest(wire.encoded(cases).encode()),
                    browser=sha(browser), latency_eligible=False, arms={k:sha(v) for k,v in arms.items()},
                    scripts={Path(p).name:sha(Path(p)) for p in (__file__, paired_run.__file__,
                            paired_tasks.__file__, wire.__file__, paired_report.__file__, kimi.__file__)})
    manifest = inputs()
    require(len(set(manifest["arms"].values())) == 2, "duplicate_agent")
    dump(out/"manifest.json", manifest)
    rows = []
    with (out/"trials.jsonl").open("x") as log:
        for i, case in enumerate(CASES):
            for order, arm in enumerate("AB" if i % 2 == 0 else "BA", 1):
                require(inputs() == manifest, "changed_inputs")
                row = trial(browser, arms[arm], cases[case], arm, order)
                rows.append(row)
                print(wire.encoded(row), file=log, flush=True)
                print(case, arm, row["passed"], row["pages"], len(row["requests"]), row["errors"], flush=True)
                require(not any(c.get("status") in (401,402,403) for c in row["requests"]), "authorization_or_quota")
    require(manifest == inputs() and rows == [json.loads(s) for s in (out/"trials.jsonl").read_text().splitlines()],
            "changed_evidence")
    usage = {a:paired_report.token_ledger(c for r in rows if r["arm"]==a for c in r["requests"]) for a in arms}
    report = dict(total=len(rows), passed=sum(r["passed"] for r in rows), usage=usage, vendor_verified=False,
                  cost=paired_report.price_envelope(usage["A"],usage["B"]), latency_eligible=False,
                  manifest=sha(out/"manifest.json"), trials=sha(out/"trials.jsonl"))
    dump(out/"report.json", report)
    return report["passed"] == report["total"]


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--live", action="store_true", required=True)
    for arg in ("baseline", "candidate", "browser", "out"):
        parser.add_argument("--"+arg, type=Path, required=True)
    opts = parser.parse_args()
    raise SystemExit(0 if compare(opts.baseline, opts.candidate, opts.browser, opts.out) else 1)
