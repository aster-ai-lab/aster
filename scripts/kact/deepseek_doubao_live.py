"""Verify K DeepSeek and Doubao search providers against loopback fixtures through real Kimi ACP."""
import argparse
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import tempfile
import threading

import kimi
from candidate import dump
from live_features import history, launch, output, require
from paired_report import token_ledger, units
from paired_run import utc
from qualification import unique
from toolchain import sha

PROVIDERS = ("deepseek", "doubao")
KEY = {name: "synthetic-" + name + "-fixture-key" for name in PROVIDERS}
LINK = "https://example.org/test/ginkgo"
PARAMS = dict(query="silver ginkgo", limit=1, format="json", full_text_bytes=512)
PROMPT = ("Call web_search exactly once with exactly the following JSON arguments. Never retry or use "
          "other tools. Return only the first result title, or FAILED if unsuccessful. Arguments: ")
CASES = dict(missing="provider_not_ready", web=None, permission="provider_permission",
             quota="provider_quota", unauthorized="provider_authentication", rate="provider_rate_limited")


def fixture(provider, case):
    ds = provider == "deepseek"
    if case == "web":
        if ds:
            return 200, dict(results=[dict(title="Ginkgo-914", url=LINK, snippet="Ginkgo evidence 508", summary="Full summary")])
        return 200, dict(ResponseMetadata=dict(RequestId="req-914"),
                         Result=dict(WebResults=[dict(Title="Ginkgo-914", Url=LINK, Snippet="Ginkgo evidence 508", Summary="Full summary")]))
    message = "Rejected " + KEY[provider]
    if ds:
        status = dict(quota=402, permission=403, rate=429, unauthorized=401)[case]
        return status, dict(error=dict(message=message))
    status = dict(quota=200, permission=200, rate=200, unauthorized=400)[case]
    code = dict(quota="10406", permission="100013", rate="FlowLimitExceeded", unauthorized="InvalidAccessKey")[case]
    return status, dict(ResponseMetadata=dict(RequestId="req-err", Error=dict(Code=code, Message=message)))


def request_body(provider):
    if provider == "deepseek":
        return dict(query=PARAMS["query"], count=10, need_content=False)
    return dict(Query=PARAMS["query"], SearchType="web", Count=10)


def canonical(data):
    return json.dumps(data, sort_keys=True, allow_nan=False)


class Endpoint(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        self.connection.settimeout(4)
        self.server.checks.append(False)
        provider = self.server.provider
        n = int(self.headers.get("Content-Length", "0"))
        if not 0 < n < 8192:
            self.send_error(400)
            return
        payload = json.loads(self.rfile.read(n), object_pairs_hook=unique)
        self.server.checks[-1] = (
            self.path == "/" + provider
            and self.headers.get_all("Authorization") == ["Bearer " + KEY[provider]]
            and not any(k in self.headers for k in ("Cookie", "x-api-key", "X-Project-Id",
                                                    "X-AnySearch-Client", "X-Tavily-Access-Mode", "Transfer-Encoding"))
            and canonical(payload) == canonical(request_body(provider))
        )
        status, reply = fixture(provider, self.server.case)
        body = json.dumps(reply).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def trial(binary, provider, case):
    params = dict(PARAMS, engines=[provider])
    row = dict(arm="B", provider=provider, case=case, binary=sha(binary), utc=utc(), processes=[])
    with tempfile.TemporaryDirectory(prefix="llm-search-") as tmp, kimi.Meter(request_limit=8) as meter, \
            HTTPServer(("127.0.0.1", 0), Endpoint) as server:
        root = Path(tmp).resolve()
        work, env = kimi.isolated(root)
        env.pop("DEEPSEEK_API_KEY", None)
        env.pop("DOUBAO_SEARCH_API_KEY", None)
        overlay = Path(meter.overlay(root))
        require(overlay.resolve().is_relative_to(root), "overlay")
        with overlay.open("a") as f:
            print("\nsearch {", file=f)
            for name in PROVIDERS:
                print(f'engine "{name}" {{ endpoint = "http://127.0.0.1:{server.server_port}/{name}"', file=f)
                if case != "missing" or name != provider:
                    print(f'api_key = "{KEY[name]}"', file=f)
                print("}", file=f)
            print("}", file=f)
        env["ASTER_CONFIG"] = str(overlay)
        server.provider, server.case, server.checks = provider, case, []
        thread = threading.Thread(target=server.serve_forever, args=(0.05,))
        thread.start()
        try:
            meter.start(dict(prompt=PROMPT))
            with launch(binary, env, work, [], "web_engine_" + provider, row) as wire:
                wire.search_params = params
                answer = wire.prompt(PROMPT + json.dumps(params), provider)
                events = history.facts_path(work, wire.session).read_bytes().splitlines()
                payload, = [f["payload"] for f in map(json.loads, events) if f["type"] == "tool.result"]
                text_out = (payload.get("receipt") or {}).get("output") or payload.get("output", "")
                expected = CASES[case]
                row.update(
                    args=list(wire.call_details.values()) in ([params], [params | {"variant": "WebSearch"}]),
                    answer=answer == ("FAILED" if expected else "Ginkgo-914"),
                    safe=all(key not in text_out + answer for key in KEY.values()),
                    url=LINK in text_out,
                    summary="Ginkgo evidence 508" in text_out,
                    tools=[(t["name"], t["status"]) for t in wire.row["tools"]] == [
                        ("web_search", "failed" if expected else "completed")
                    ],
                )
                meta = json.loads(text_out)["metadata"]
                failures = meta["engine_failures"]
                outcomes = meta["engine_outcomes"]
                row.update(
                    selected=meta["selected_engines"] == [provider],
                    failures=[f["kind"] for f in failures] == ([expected] if expected else []),
                    attempts=len(outcomes),
                    setup=case != "missing" or failures == [dict(
                        engine=provider, provider=None, kind="provider_not_ready",
                        transient=False, retry_after_seconds=None
                    )],
                    engine=all(
                        o.get("shortcut") == o.get("provider") == provider
                        and o.get("kind") == ("failure" if expected else "success")
                        and o.get("failure_kind") == expected
                        for o in outcomes
                    ),
                )
        except Exception as exc:
            row["failure"] = type(exc).__name__
        finally:
            server.shutdown()
            thread.join()
            row.update(checks=server.checks, requests=meter.stop())
            row.pop("processes")
    return row


def passed(row):
    success = CASES[row["case"]] is None
    attempts = int(row["case"] != "missing")
    return (
        "failure" not in row
        and row["checks"] == [True] * attempts
        and row["attempts"] == attempts
        and row["url"] is success
        and row["summary"] is success
        and all(row[k] is True for k in ("args", "answer", "tools", "safe", "selected", "failures", "setup", "engine"))
        and [c.get("finish") for c in row["requests"] if c.get("stream")] == ["tool_calls", "stop"]
        and all(
            c.get("model") == kimi.MODEL == c.get("returned_model")
            and c.get("status") == 200
            and c.get("sent_usage") and c.get("sent_finish") and not c.get("error")
            and c.get("request_sha256") and c.get("response_sha256")
            for c in row["requests"]
        )
    )


def summarize(manifest, rows):
    require(len(rows) == len(PROVIDERS) * len(CASES), "trial_count")
    for row in rows:
        require(row["binary"] == manifest["binary"]["sha256"], "binary_mismatch")
    by_provider = {p: [r for r in rows if r["provider"] == p] for p in PROVIDERS}
    return dict(
        schema="aster.k.deepseek-doubao-live.v1",
        model=manifest["model"]["identifier"],
        binary=manifest["binary"],
        total=len(rows),
        passed=sum(1 for r in rows if passed(r)),
        providers={
            p: dict(
                tested=len(rs),
                passed=sum(1 for r in rs if passed(r)),
                usage=token_ledger([c for r in rs for c in r["requests"]]),
            )
            for p, rs in by_provider.items()
        },
        usage=token_ledger([c for r in rows for c in r["requests"]]),
        runner=sha(Path(__file__)),
        meter=sha(Path(kimi.__file__)),
        release_eligible=False,
    )


def audit(root):
    manifest = json.loads((root / "manifest.json").read_bytes(), object_pairs_hook=unique)
    rows = [json.loads(line, object_pairs_hook=unique) for line in (root / "trials.jsonl").read_text().splitlines() if line.strip()]
    report = summarize(manifest, rows)
    archived = json.loads((root / "report.json").read_bytes(), object_pairs_hook=unique)
    require(report == archived, "report_mismatch")
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", type=Path, help="K candidate aster-acp binary")
    parser.add_argument("out", type=Path)
    args = parser.parse_args()
    if args.live:
        binary = args.live.resolve(strict=True)
        args.out.mkdir(mode=0o700, parents=True)
        manifest = dict(
            schema="aster.k.deepseek-doubao-manifest.v1",
            model=kimi.spec(),
            binary=dict(sha256=sha(binary), build=output(binary, "--build-id")),
            runner=sha(Path(__file__)),
            meter=sha(Path(kimi.__file__)),
            release_eligible=False,
        )
        dump(args.out / "manifest.json", manifest)
        rows = []
        with (args.out / "trials.jsonl").open("x") as ledger:
            for provider in PROVIDERS:
                for case in CASES:
                    row = trial(binary, provider, case)
                    rows.append(row)
                    ledger.write(json.dumps(row, sort_keys=True) + "\n")
                    ledger.flush()
                    print(f"{provider:8s} {case:12s} ok={passed(row)} checks={row.get('checks')} "
                          f"failures={row.get('failures')} fail={row.get('failure')}", flush=True)
        report = summarize(manifest, rows)
        dump(args.out / "report.json", report)
        print(json.dumps(report, indent=2), flush=True)
        if report["passed"] != report["total"]:
            raise SystemExit(1)
    else:
        print(json.dumps(audit(args.out), indent=2))


if __name__ == "__main__":
    main()
