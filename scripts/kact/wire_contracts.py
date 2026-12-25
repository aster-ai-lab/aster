"""Synthetic JSON-RPC framing, correlation and method dispatch over actual ACP pipes."""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import random
import tempfile
import time

from candidate import dump
from paired_report import distribution
from session_contracts import Peer
from toolchain import sha

SEED = 220952
FRAMES = ("compact", "utf8", "crlf", "fragmented")
SECRET = "private-placeholder-77"
ACL = ('default_model="offline/test"\nproviders "offline" {'
       f' api_key="{SECRET}" base_url="http://127.0.0.1:9/v1" models "test" {{}} }}\n')


def methods():
    fork = dict(sessionId="missing", cwd=".", mcpServers=[])
    return [
        ("_aster/health", {}, {"ok": True}),
        ("authenticate", dict(methodId="none"), {}),
        ("authenticate", dict(methodId=""), {}),
        ("authenticate", dict(methodId="local", _meta={"ui": "测试"}), {}),
        ("session/cancel", dict(sessionId="not-active"), -32601),
        ("session/list", {}, -32601),
        ("session/close", fork, -32601),
        ("session/fork", fork, -32601),
        ("session/resume", fork, -32601),
        ("example/unknown", {"name": "未知"}, -32601),
        ("_aster/example/missing", {}, -32601),
        ("_aster/git/worktree/unknown", {}, -32601),
        ("session/prompt", {}, -32602),
        ("session/load", {"sessionId": "missing"}, -32602),
        ("session/new", {"cwd": ".", "mcpServers": 5}, -32602),
        ("session/set_mode", {}, -32602),
        ("session/set_model", {}, -32602),
        ("session/set_config_option", {}, -32602),
        ("_aster/session/info", {}, -32602),
        ("_aster/session/prompt_status/v1", {}, -32602),
        ("_aster/interject/v2", {}, -32602),
        ("_aster/compact_conversation/v1", {}, -32602),
        ("authenticate", {"methodId": False}, -32602),
        ("authenticate", {}, -32602),
        ("session/fork", {"sessionId": "missing"}, -32602),
        ("session/resume", {"cwd": "."}, -32602),
    ]


def corpus():
    rng = random.Random(SEED)
    fields = [0, 1, -1, 2**31-1, 2**31, -2**31, 2**53, -2**53, 2**63-1, -2**63, "",
              "0", "1", "null", r'abc"def/ghi', "k\n2\t3", "汉字🌲", "e\u0301", "é", "λ" * 512]
    for i, (method, params, expected) in enumerate(methods()):
        for j, key in enumerate(fields):
            for k, framing in enumerate(FRAMES):
                extra = dict(version=1, choices=[True, None, False, j], label=f"配置 {j} 🍁", text="\n\t\\")
                obj = dict(jsonrpc="2.0", id=key, method=method, params=params, extension=extra)
                keys = list(obj.keys())
                rng.shuffle(keys)
                raw = json.dumps({n:obj[n] for n in keys}, ensure_ascii=k == 0,
                                 separators=(",", ":") if k == 0 else (", ", ": "))
                if k == 2:
                    raw = "   " + raw + " \r"
                yield f"{i:02d}-{j:02d}-{k}", method, framing, key, expected, (raw+"\n").encode()


def write(peer, data, split):
    if split:
        # Split inside an encoded scalar, then deliver the line terminator on its own.
        pos = next(i for i, value in enumerate(data) if value > 127) + 1
        for chunk in (data[:1], data[1:pos], data[pos:-1], data[-1:]):
            peer.proc.stdin.write(chunk)
            peer.proc.stdin.flush()
    else:
        peer.proc.stdin.write(data)
        peer.proc.stdin.flush()


def receive(peer):
    reply = peer.messages.get(timeout=10)
    if type(reply) is not dict or "method" in reply or SECRET in json.dumps(reply):
        raise ValueError("Invalid response, unexpected callback or disclosure")
    return reply


def check(reply, key, expected):
    if reply.get("jsonrpc") != "2.0" or type(reply.get("id")) is not type(key) or reply["id"] != key:
        return "correlation"
    if isinstance(expected, dict):
        return None if reply.get("result") == expected and "error" not in reply else "result"
    error = reply.get("error", {})
    if "result" in reply or error.get("code") != expected:
        return "code"
    message = {-32601: "Method not found", -32602: "Invalid params"}[expected]
    return None if error.get("message") == message else "message"


def framing(peer, arm):
    rows = []
    for case, method, mode, key, expected, raw in corpus():
        start = time.perf_counter_ns()
        write(peer, raw, mode == "fragmented")
        response = receive(peer)
        elapsed = (time.perf_counter_ns()-start) / 1e6
        failure = check(response, key, expected)
        rows.append(dict(arm=arm, case=case, method=method, framing=mode, ms=elapsed, bytes=len(raw),
                         response=response, input_sha256=hashlib.sha256(raw).hexdigest(), failure=failure))
    return rows


def invalid_frames(peer):
    # Rust drops some invalid inputs and K returns explicit JSON-RPC errors.
    # Keep this diagnostic separate and compare actual wire behavior as well.
    packets = {
        "truncated": b'{"jsonrpc":',
        "not-object": b'[]',
        "empty": b'{}',
        "invalid-id": b'{"id":true,"jsonrpc":"2.0","method":"_aster/health","params":{}}',
        "fractional-id": b'{"id":3.4,"jsonrpc":"2.0","method":"_aster/health","params":{}}',
        "duplicate-id": b'{"id":5,"jsonrpc":"2.0","method":"_aster/health","params":{},"id":6}',
        "duplicate-method": b'{"id":5,"jsonrpc":"2.0","method":"_aster/health","params":{},"method":"other"}',
        "conflicting-body": b'{"id":5,"jsonrpc":"2.0","method":"_aster/health","params":{},"result":{}}',
    }
    result = {}
    for k, raw in packets.items():
        fence = dict(id="fence", jsonrpc="2.0", method="_aster/health", params={})
        payload = b"\n".join([raw, json.dumps(fence).encode(), b""])
        write(peer, payload, False)
        responses = []
        for _ in range(3):
            packet = receive(peer)
            if packet.get("id") == "fence":
                if check(packet, "fence", {"ok":True}):
                    raise ValueError("The process did not recover")
                break
            responses.append(packet)
        else:
            raise ValueError("Missing response fence")
        result[k] = responses
    return result


def measure(arms, out):
    out.mkdir(parents=True)
    inputs = {k:sha(v) for k, v in arms.items()}
    manifest = dict(schema="aster.k.wire.v1", seed=SEED, arms=inputs, live=False, release_eligible=False,
                    runner=sha(Path(__file__)), peer=sha(Path(__file__).with_name("session_contracts.py")))
    dump(out / "manifest.json", manifest)
    replies, diagnostics, counts = {}, {}, {}
    raw = out / "trials.jsonl"
    with raw.open("x", encoding="utf8") as log:
        for arm, binary in arms.items():
            with tempfile.TemporaryDirectory() as tmp:
                with Peer(binary, Path(tmp), acl=ACL) as peer:
                    rows = framing(peer, arm)
                    diagnostics[arm] = invalid_frames(peer)
            for row in rows:
                print(json.dumps(row, ensure_ascii=False), file=log)
            replies[arm] = rows
            failed = [x for x in rows if x["failure"]]
            counts[arm] = dict(total=len(rows), passed=len(rows)-len(failed),
                               failures=Counter(x["method"]+"."+x["failure"] for x in failed),
                               latency_ms=distribution(x["ms"] for x in rows))
            print(arm, counts[arm]["passed"], "/", len(rows), counts[arm]["failures"], flush=True)
    if inputs != {k:sha(v) for k,v in arms.items()} or manifest["runner"] != sha(Path(__file__)):
        raise ValueError("Changed test inputs")
    contradictions, details = [], Counter()
    for a,b in zip(replies["A"], replies["B"], strict=True):
        if a["case"] != b["case"] or a["input_sha256"] != b["input_sha256"]:
            raise ValueError("Mismatched test cases")
        if a["failure"] or b["failure"]:
            contradictions.append(a["case"])
        if a["response"] != b["response"]:
            details[a["method"]] += 1
    invalid = [k for k,v in diagnostics["B"].items() if len(v) != 1 or v[0].get("error", {}).get("code")
               != (-32700 if k == "truncated" else -32600) or v[0].get("id") is not None]
    differences = [k for k in diagnostics["A"] if diagnostics["A"][k] != diagnostics["B"][k]]
    result = dict(manifest=sha(out / "manifest.json"), trials=sha(raw), metrics=counts, failures=contradictions,
                  response_differences=details, diagnostics=diagnostics, malformed_differences=differences,
                  malformed_candidate_failures=invalid, release_eligible=False)
    dump(out / "report.json", result)
    return not contradictions and not invalid and not details


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--baseline", type=Path, required=True)
    p.add_argument("--candidate", type=Path, required=True)
    p.add_argument("--out", type=Path, required=True)
    args = p.parse_args()
    arms = {"A":args.baseline.resolve(strict=True), "B":args.candidate.resolve(strict=True)}
    if sha(arms["A"]) == sha(arms["B"]):
        p.error("Two distinct executables are required")
    raise SystemExit(int(not measure(arms, args.out)))
