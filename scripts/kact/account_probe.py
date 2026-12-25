"""Test imported Linux account routes without third-party credentials or egress.

Only the isolated transport labels use the imported account namespace. All
generation and token receipts come from the fixed Kimi connection on the host.
"""
import argparse
import json
import secrets
from pathlib import Path
import subprocess

from candidate import dump, output
import kimi
import linux_runtime as runtime
from live_cli import require
import paired_report as metrics
import paired_run
import paired_tasks
import provider_kimi
import provider_wire
from toolchain import sha


TLS_CASES = ("wrong_name", "untrusted")


def exercise(cmd, spec, task, row):
    alias = spec["account"] + "/" + kimi.MODEL
    work = str(runtime.WORK)
    require(output(*cmd, "--build-id") == spec["build_id"], "wrong_binary")
    with subprocess.Popen([*cmd, "--cwd", work, "--model", alias, "--import-accounts", spec["account"],
                           "--configured-models-only"], stdin=-1, stdout=-1, stderr=subprocess.DEVNULL,
                          start_new_session=True) as proc:
        peer = paired_run.Wire(proc, row, 160)
        try:
            init, _ = peer.call("initialize", dict(protocolVersion=1, clientCapabilities={}))
            require(init["protocolVersion"] == 1 and init["_meta"]["asterCode"] is True
                    and init["_meta"]["modelState"]["currentModelId"] == alias, "account_not_selected")
            opened, _ = peer.call("session/new", dict(cwd=work, mcpServers=[], _meta={"aster/modelId":alias}))
            peer.session = opened["sessionId"]
            row["selected_transport"] = opened["models"]["currentModelId"]
            require(row["selected_transport"] == alias, "wrong_transport")
            try:
                event, _ = peer.call("session/prompt", dict(sessionId=peer.session, _meta={"promptId":task["id"]},
                                     prompt=[dict(type="text", text=task["prompt"])]))
            except RuntimeError:
                if (spec.get("tls_check") not in TLS_CASES or type(row.get("rpc_error")) is not int
                        or peer.text or row["tools"] or row["approvals"]):
                    raise
                row["refused"] = True
                return
            require("tls_check" not in spec, "accepted_invalid_certificate")
            row.update(stop=event["stopReason"], usage=event.get("_meta",{}).get("usage"),
                       correlated=event.get("_meta",{}).get("promptId") == task["id"])
            answer = "".join(peer.text)
            row.update(paired_tasks.grade(task, answer, row["read_ok"]), answer_sha256=kimi.digest(answer.encode()))
        finally:
            # The reaped process measures docker exec. Never attribute its resources to ACP.
            stopped = {}
            paired_run.finish(proc, stopped, 35)
            peer.reader.join(timeout=2)
            row["exit"] = stopped["exit"]
            row["tools"] = [dict(kind=t["kind"], status=t["status"]) for t in row["tools"]]
    require(row["exit"] == 0 and row["correlated"] and row["stop"] == "end_turn" and
            not row["approvals"] and row["correct"], "turn_failed")


def check_receipts(row, task):
    calls = row["requests"]
    require(calls and any(c.get("has_prompt") and c["stream"] for c in calls) and
            all(c.get("status") == 200 and c.get("returned_model") == c["model"] == kimi.MODEL and
                not c.get("error") and not c.get("model_changed") and c.get("sent_finish") and
                c.get("response_sha256") and c.get("request_sha256") for c in calls), "incomplete_receipts")
    require(not task["files"] or (row["read_ok"] and any(c.get("finish") == "tool_calls" for c in calls)),
            "missing_tool_result")
    if row["account"] == "codex":
        changes = row["transformations"]
        require(not row["errors"] and len(changes) == len(calls) and
                all(t["protocol"] == "openai-responses" and c["request_sha256"] == t["upstream_sha256"]
                    and c["response_sha256"] == t["model_reply_sha256"] and t["native_reply_sha256"]
                    for c,t in zip(calls, changes, strict=True)), "unbound_transform")
        if task["files"]:
            require(any(t["calls"] for t in changes) and any(t["results"] for t in changes), "missing_transform")
    row["reconciliation"] = metrics.reconciled(row)
    require(row["reconciliation"] == "match", "usage_mismatch")


def trial(task, binary, spec):
    account = spec["account"]
    row = dict(task=task["id"], account=account, utc=paired_run.utc(), ok=False, requests=[])
    require(kimi.spec() == spec["model"], "changed_model")
    with kimi.Meter(request_limit=8) as meter:
        adapter = provider_kimi.Gateway("openai-responses", meter) if account == "codex" else meter
        adapter.start(task)
        try:
            try:
                with runtime.container(binary, spec, adapter, task) as cmd:
                    exercise(cmd, spec, task, row)
            finally:
                row["requests"] = adapter.stop()
                if adapter is not meter:
                    row.update(transformations=adapter.traces, errors=adapter.errors)
            check_receipts(row, task)
            row["ok"] = True
        except Exception as error:
            label = str(error)
            row["failure"] = label if type(error) is ValueError and label.isidentifier() else type(error).__name__
    return row


def negative_tls(task, binary, spec, check):
    account = spec["account"]
    row = dict(task=task["id"], account=account, utc=paired_run.utc(), ok=False, tls_check=check, requests=[])
    fixture = spec | dict(tls_check=check, handshake={})

    class NoUpstream:
        token = secrets.token_hex(24)

    try:
        with runtime.container(binary, fixture, NoUpstream(), task) as cmd:
            exercise(cmd, fixture, task, row)
        row.update(fixture["handshake"])
        expected = "TLSV1_ALERT_UNKNOWN_CA" if check == "untrusted" else "SSLV3_ALERT_BAD_CERTIFICATE"
        require(row.get("exit") == 0 and row.get("refused") and row.get("accepted") == 0
                and row.get("rpc_error") == -32603 and set(row.get("alerts", [])) == {expected},
                "unverified_handshake")
        row["ok"] = True
    except Exception as error:
        label = str(error)
        row["failure"] = label if type(error) is ValueError and label.isidentifier() else type(error).__name__
    return row


def run(build_dir, out):
    manifest = build_dir/"build.json"
    binary = build_dir/"aster-acp"
    build = json.loads(manifest.read_text())
    target = build["target"]
    require(target in ("linux-arm64", "linux-x64", "linux-arm64-musl", "linux-x64-musl")
            and build["schema"] == "aster.k.transport.v1" and build["product"] == "aster-acp"
            and not binary.is_symlink() and sha(binary) == build["k"]["sha256"], "unexpected_artifact")
    cases = {t["id"]: t for t in paired_tasks.tasks() if t["id"] in provider_kimi.CASES}
    require(tuple(sorted(cases)) == tuple(sorted(provider_kimi.CASES)), "changed_task_set")

    def definition():
        sources = [__file__, runtime.__file__, runtime.RELAY, provider_kimi.__file__, provider_wire.__file__,
                   kimi.__file__, paired_run.__file__, metrics.__file__, paired_tasks.__file__]
        return dict(schema="aster.k.account-import.v2", tls_negative=TLS_CASES, model=kimi.spec(), userspace=runtime.IMAGE,
                    platform="linux/" + ("arm64" if "arm64" in target else "amd64"), target=target,
                    build=sha(manifest), binary=sha(binary), build_id=build["k"]["build_id"],
                    sites=list(runtime.ACCOUNT_SITES), cases=provider_kimi.CASES, dataset=paired_tasks.fingerprint(),
                    scripts={Path(p).name:sha(Path(p)) for p in sources}, network="internal_isolated_test_net_1",
                    codex_body="responses_to_chat", grok_body="unaltered", synthetic_accounts=True,
                    vendor_verified=False, latency_eligible=False, release_eligible=False)

    out.mkdir(mode=0o700, parents=True)
    spec = definition()
    dump(out/"manifest.json", spec)
    rows = []
    with (out/"trials.jsonl").open("x", encoding="utf8") as sink:
        for account in runtime.ACCOUNT_SITES:
            for name in provider_kimi.CASES:
                row = trial(cases[name], binary, spec | dict(account=account))
                sink.write(provider_wire.encoded(row) + "\n")
                sink.flush()
                print(account, name, row["ok"], row.get("failure",""), len(row["requests"]), flush=True)
                rows.append(row)
                require(not any(c.get("status") in (401, 402, 403) for c in row["requests"]), "denied")
    rejected = []
    with (out/"tls-negative.jsonl").open("x", encoding="utf8") as sink:
        for account in runtime.ACCOUNT_SITES:
            for check in TLS_CASES:
                row = negative_tls(cases[provider_kimi.CASES[0]], binary, spec | dict(account=account), check)
                sink.write(provider_wire.encoded(row) + "\n")
                sink.flush()
                print(account, check, row["ok"], row.get("failure", ""), row.get("alerts", []), flush=True)
                rejected.append(row)
    require(rejected == [json.loads(line) for line in (out/"tls-negative.jsonl").read_text().splitlines()],
            "changed_tls_inputs")
    require(spec == definition() and rows == [json.loads(line) for line in (out/"trials.jsonl").read_text().splitlines()],
            "changed_inputs")
    passed = sum(r["ok"] for r in rows)
    dump(out/"report.json", dict(manifest=sha(out/"manifest.json"), trials=sha(out/"trials.jsonl"),
         passed=passed, total=len(rows), vendor_verified=False, latency_eligible=False, release_eligible=False,
         tls_negative=dict(passed=sum(r["ok"] for r in rejected), total=len(rejected),
                           ledger=sha(out/"tls-negative.jsonl")),
         usage=metrics.token_ledger(c for r in rows for c in r["requests"])))
    return passed == len(rows) and all(r["ok"] for r in rejected)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--build", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--live", action="store_true", required=True)
    args = parser.parse_args()
    raise SystemExit(int(not run(args.build.resolve(strict=True), args.out.resolve())))
