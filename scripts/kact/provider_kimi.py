"""Exercise the ACP native provider paths with one configured Kimi model.

The proxy is test code. It terminates a private synthetic protocol endpoint and
translates actual Kimi tool and answer frames. No vendor credentials or user
content are accepted. This is not a vendor-service or latency benchmark.
"""
import argparse
import hmac
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import secrets
import tempfile
import threading

import kimi
from candidate import dump
from live_cli import require
import paired_run
from paired_tasks import tasks
import paired_tasks
import paired_report as metrics
import provider_wire as wire
import provider_cursor as cursor
from toolchain import sha


NATIVE = {
    "cursor": (cursor.RUN, "authorization"),
    "gemini": ("/v1/models/" + kimi.MODEL + ":streamGenerateContent?alt=sse", "x-goog-api-key"),
    "anthropic": ("/v1/messages", "x-api-key"),
    "openai-responses": ("/v1/responses", "authorization"),
    "glm": ("/api/paas/v4/chat/completions", "authorization"),
}
PROTOCOLS = (*NATIVE, "kimi", "openai")
CASES = ("python-02", "read_file-01", "read_reason-02")


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def do_POST(self):
        self.close_connection = True
        self.connection.settimeout(30)
        adapter = self.server
        path, auth = NATIVE[adapter.protocol]
        expected = ("Bearer " if auth == "authorization" else "") + adapter.token
        if not hmac.compare_digest(
                self.headers.get(auth, "").encode(), expected.encode()):
            adapter.errors.append("endpoint_or_auth")
            return self.send_error(403)
        if adapter.protocol == "cursor" and self.path == cursor.CATALOG:
            size = int(self.headers.get("Content-Length", "0"))
            if size < 2 or size > 4096 or json.loads(self.rfile.read(size)) != {"customModelIds": []}:
                return self.send_error(400)
            body = wire.encoded(dict(models=[dict(modelId=kimi.MODEL, displayModelId=kimi.MODEL)])).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path != path:
            adapter.errors.append("endpoint")
            return self.send_error(404)
        data = dict(protocol=adapter.protocol)
        adapter.traces.append(data)
        upstream = HTTPConnection("127.0.0.1", adapter.meter.server_port, timeout=180)
        duplex = cursor.Connect(self) if adapter.protocol == "cursor" else None
        try:
            if duplex:
                raw, request = duplex.request(data)
            else:
                size = int(self.headers["Content-Length"])
                require(0 < size <= kimi.MAX_BYTES, "size")
                raw = self.rfile.read(size)
                require(len(raw) == size, "truncated")
                body = json.loads(raw)
                request = body if adapter.protocol == "glm" else wire.to_chat(adapter.protocol, body)
            payload = raw if adapter.protocol == "glm" else wire.encoded(request).encode()
            data.update(native_sha256=kimi.digest(raw), upstream_sha256=kimi.digest(payload),
                        results=sum(m["role"] == "tool" for m in request["messages"]),
                        declarations=len(request.get("tools", [])))
            upstream.request("POST", "/v1/chat/completions", payload, {
                "Authorization": "Bearer " + adapter.meter.token, "Content-Type": "application/json"})
            response = upstream.getresponse()
            require(response.status == 200 and response.headers.get_content_type() == "text/event-stream",
                    "upstream_failed")
            original = response.read(kimi.MAX_BYTES + 1)
            require(len(original) <= kimi.MAX_BYTES, "oversize")
            if adapter.protocol == "glm":
                # PaaS has its own endpoint. Neither payload is rewritten.
                frames, calls = original, len(wire.aggregate(original)[1])
            else:
                frames, calls = duplex.reply(original) if duplex else wire.transcode(adapter.protocol, original)
            data.update(model_reply_sha256=kimi.digest(original), native_reply_sha256=kimi.digest(frames), calls=calls)
        except Exception as error:
            adapter.errors.append(str(error) if type(error) is ValueError and str(error) in (
                "invalid_usage", "incomplete_upstream", "wrong_model_or_encoding", "unexpected_choice",
                "upstream_failed", "missing_tool_result", "changed_upstream_model") else type(error).__name__)
            if not duplex or not duplex.sent:
                self.send_error(502)
            return
        finally:
            upstream.close()
        if duplex:
            return duplex.finish(frames)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(frames)))
        self.end_headers()
        self.wfile.write(frames)


class Gateway(ThreadingHTTPServer):
    daemon_threads = False
    block_on_close = True

    def __init__(self, protocol, meter):
        self.protocol, self.meter = protocol, meter
        self.token = secrets.token_hex(32)
        self.errors, self.traces = [], []
        super().__init__(("127.0.0.1", 0), Handler)

    def handle_error(self, request, client_address):
        self.errors.append("transport")

    def overlay(self, root):
        native = self.protocol in NATIVE
        target = self if native else self.meter
        overlay = root/"fixture.acl"
        root_path = "" if self.protocol == "glm" else "/v1"
        overlay.write_text('providers "kimi-03" {\n protocol="%s"\n base_url="http://127.0.0.1:%d%s"\n'
                           ' api_key="%s"\n models "k3.2-flash" {}\n}\n'
                           'memory { llm_extraction=false }\n' % (self.protocol, target.server_port, root_path, target.token))
        overlay.chmod(0o600)
        return overlay

    def start(self, task):
        self.meter.start(task)
        self.worker = threading.Thread(target=self.serve_forever, args=(.02,), daemon=True)
        self.worker.start()

    def stop(self):
        self.shutdown()
        self.worker.join(timeout=30)
        self.server_close()
        return self.meter.stop()


def trial(arm, binary, task, protocol, order, *, factory=kimi.Meter):
    server = Gateway(protocol, factory(request_limit=8))
    with tempfile.TemporaryDirectory(prefix="k-provider-") as root:
        row = paired_run.run(arm, binary, task, 1, order, protocol+"-"+task["id"], server, Path(root).resolve(), 120)
    receipts = row["requests"]
    confirmed = bool(receipts) and all(
        r.get("status") == 200 and r.get("returned_model") == kimi.MODEL and not r.get("model_changed")
        and r.get("request_sha256") and r.get("response_sha256") and r.get("sent_finish") is True
        and not r.get("error") for r in receipts)
    matched = not server.errors
    if protocol in NATIVE:
        matched = matched and len(receipts) == len(server.traces) and all(
            record.get("upstream_sha256") == receipt.get("request_sha256") and record.get("native_reply_sha256")
            and record.get("model_reply_sha256") == receipt.get("response_sha256")
            for record, receipt in zip(server.traces, receipts))
        if task["files"]:
            matched = matched and any(t.get("calls") for t in server.traces) and any(t.get("results") for t in server.traces)
    result = {key: row.get(key) for key in (
        "task", "arm", "order", "utc", "completed", "correct", "read_ok", "usage_complete", "selected_model",
        "stop", "exit", "failure", "wall_ms", "ttft_ms", "cpu_ms", "peak_rss_bytes", "approvals", "denied",
        "tools", "requests")}
    result.update(protocol=protocol, transcoded=protocol in NATIVE and protocol != "glm", confirmed=confirmed,
                  matched=bool(matched), errors=server.errors, transformations=server.traces,
                  answer_sha256=kimi.digest(row.get("answer", "").encode()),
                  passed=bool(row["passed"] and confirmed and matched and row["usage_complete"] and
                              row.get("selected_model") == kimi.SELECTED and row.get("approvals") == 0))
    return result


def compare(baseline, candidate, out, protocols):
    require(protocols and len(set(protocols)) == len(protocols) and set(protocols) <= set(PROTOCOLS),
            "invalid_protocols")
    out.mkdir(mode=0o700, parents=True, exist_ok=False)
    agents = dict(A=baseline.resolve(strict=True), B=candidate.resolve(strict=True))
    arms = {k: sha(bin) for k, bin in agents.items()}
    require(arms["A"] != arms["B"], "identical_arms")
    settings = kimi.spec()
    model = settings | dict(request_body="transcoded_for_native_only", native_protocols=list(NATIVE))
    source = {p.name: sha(p) for p in map(Path, [__file__, wire.__file__, cursor.__file__, kimi.__file__,
                                                paired_run.__file__, paired_tasks.__file__, metrics.__file__])}
    cases = {t["id"]: t for t in tasks() if t["id"] in CASES}
    require(set(cases) == set(CASES), "changed_cases")
    dump(out/"manifest.json", dict(schema="aster.k.provider-replay.v1", model=model, arms=arms,
         tasks=CASES, protocols=protocols, source=source, tasks_sha256=kimi.digest(wire.encoded(cases).encode()),
         vendor_verified=False, latency_eligible=False))
    trials = []
    with (out/"trials.jsonl").open("x", encoding="utf-8") as log:
        for i, protocol in enumerate(protocols):
            for j, name in enumerate(CASES):
                for order, arm in enumerate("AB" if (i + j) % 2 == 0 else "BA", 1):
                    require(kimi.spec() == settings, "model_settings_changed")
                    row = trial(arm, agents[arm], cases[name], protocol, order)
                    print(protocol, name, arm, row["passed"], len(row["requests"]), row["errors"], flush=True)
                    trials.append(row)
                    print(wire.encoded(row), file=log, flush=True)
                    require(not any(r.get("status") in (401, 402, 403) for r in row["requests"]),
                            "authentication_or_quota_rejected")
    require(arms == {k: sha(binary) for k, binary in agents.items()} and all(
        sha(Path(__file__).parent / name) == value for name, value in source.items())
        and kimi.spec() == settings and trials == [json.loads(line) for line in (out/"trials.jsonl").read_text().splitlines()],
        "changed_artifacts")
    ledger = {a: metrics.token_ledger(c for row in trials if row["arm"] == a for c in row["requests"]) for a in "AB"}
    report = dict(manifest=sha(out/"manifest.json"), trials=sha(out/"trials.jsonl"),
                  passed=sum(r["passed"] for r in trials), total=len(trials),
                  usage=ledger, cost=metrics.price_envelope(ledger["A"], ledger["B"]),
                  failures=[r["protocol"]+"/"+r["task"]+"/"+r["arm"] for r in trials if not r["passed"]],
                  vendor_verified=False, latency_eligible=False)
    dump(out/"report.json", report)
    return not report["failures"]


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--live", action="store_true", required=True)
    parser.add_argument("--baseline", type=Path, required=True)
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--protocols", nargs="+", choices=PROTOCOLS, default=PROTOCOLS)
    args = parser.parse_args()
    raise SystemExit(0 if compare(args.baseline, args.candidate, args.out, args.protocols) else 1)
