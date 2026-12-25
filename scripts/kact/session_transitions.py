"""Differential ACP state traces with a separate expected-state machine.

No inference or customer sessions. Preserve both complete transcripts, including
copy differences in the picker. Normalize only the new session ID and workspace.
"""
import argparse
from collections import Counter
from itertools import product
import json
from pathlib import Path
import random
import tempfile
import time

from candidate import dump
from paired_report import distribution
from session_contracts import Peer
from toolchain import sha


POSTURES = ("default", "plan", "auto", "yolo")
FIRST, WIDE, SMALL = MODELS = ("test/first", "test/wide", "test/small")
SEED = 951029
BATCH = 16


def cases():
    seq = list(product(POSTURES, POSTURES, POSTURES, (FIRST, WIDE),
                       ("set_model", "set_config_option"), (False, True)))
    random.Random(SEED).shuffle(seq)
    return seq


def acl(wide, small):
    return f'''default_model="test/first"
providers "test" {{
  api_key="synthetic" base_url="http://127.0.0.1:9/v1"
  models "first" {{}}
  models "wide" {{ limit = {{context={wide}}} }}
  models "small" {{ limit = {{context={small}}} }}
}}
'''


def menu(model):
    return [dict(id="model", name="Model", category="model", type="select", currentValue=model,
                 options=[dict(value=x, name=x) for x in MODELS])]


def norm(obj, sid, work):
    if isinstance(obj, dict):
        return {k: norm(v, sid, work) for k, v in obj.items()}
    if isinstance(obj, list):
        return [norm(v, sid, work) for v in obj]
    return "<id>" if obj == sid else "<cwd>" if obj == work else obj


def different(a, b, prefix=""):
    if type(a) is not type(b):
        yield prefix
    elif isinstance(a, dict):
        for key in sorted(a.keys() | b.keys()):
            if key not in a or key not in b:
                yield prefix + "." + key
            else:
                yield from different(a[key], b[key], prefix + "." + key)
    elif isinstance(a, list):
        if len(a) != len(b):
            yield prefix + ".length"
        for i, (left, right) in enumerate(zip(a, b)):
            yield from different(left, right, prefix + f"[{i}]")
    elif a != b:
        yield prefix


def run_case(peer, case, spec, limits, arm, seen):
    initial, second, last, model, channel, reverse = spec
    work = str(peer.workspace)
    selected = FIRST if model == WIDE else WIDE
    mode = initial
    sid = None
    failures = []
    trace = []

    def check(ok, label):
        if not ok:
            failures.append(label)

    def call(method, *, failure=None, **params):
        nonlocal sid
        if sid:
            params["sessionId"] = sid
        start = time.perf_counter_ns()
        response = peer.rpc(method, params)
        elapsed = (time.perf_counter_ns() - start) / 1e6
        if not sid:
            sid = response.get("result", {}).get("sessionId")
            if not isinstance(sid, str) or not sid:
                raise ValueError("missing_session")
            check(sid not in seen, "reused_session")
            seen.add(sid)
        check(response.get("jsonrpc") == "2.0", method + ".rpc")
        result = response.get("result")
        error = response.get("error")
        if failure is None:
            check(isinstance(result, dict) and "error" not in response, method + ".result")
        else:
            check("result" not in response and isinstance(error, dict) and error.get("code") == failure,
                  method + ".error")
        trace.append(dict(method=method, params=norm(params, sid, work), ms=elapsed,
                          reply=norm({k:v for k,v in response.items() if k != "id"}, sid, work)))
        return result or {}

    def info(stage):
        capacity = limits[model]
        expected = dict(sessionId=sid, cwd=work, permissionPosture=mode, model=model, resolvedModelId=model,
                        modelFingerprint=None, turns=0, turnIndex=0,
                        context=dict(used=0, total=capacity, breakdownAvailable=False, usageAvailable=False,
                                     usagePct=0, turnCount=0, freeTokens=capacity))
        observed = call("_aster/session/info")
        failures.extend(different(observed, {"result": expected}, stage))

    result = call("session/new", cwd=work, mcpServers=[],
                  _meta={"permissionPosture": initial, "aster/modelId": model})
    check(result["modes"]["currentModeId"] == mode and
          tuple(m["id"] for m in result["modes"]["availableModes"]) == POSTURES, "opening_modes")
    check(result["models"]["currentModelId"] == model and result["configOptions"] == menu(model), "opening_model")
    advertised = result["models"]["availableModels"]
    check(tuple(m["modelId"] for m in advertised) == MODELS, "advertised_models")
    for m in advertised:
        configured = m["modelId"] != FIRST
        check(m["_meta"]["contextWindowKnown"] == configured and
              m["_meta"].get("totalContextTokens") == (limits[m["modelId"]] if configured else None), "declared_limit")
    info("new")
    check(call("session/set_mode", modeId=second) == {}, "mode")
    mode = second
    info("changed_mode")
    call("session/set_mode", modeId=f"invalid-{case}", failure=-32602)
    info("rejected_mode")

    def posture():
        nonlocal mode
        response = call("_aster/permission_posture", posture=last)
        check(response == dict(result=dict(sessionId=sid, permissionPosture=last)), "posture")
        mode = last
        info("posture")

    def change():
        nonlocal model
        if channel == "set_model":
            check(call("session/set_model", modelId=selected) == {"_meta": {"reasoningEffort": "default"}}, channel)
        else:
            check(call("session/set_config_option", configId="model", value=selected)
                  == {"configOptions": menu(selected)}, channel)
        model = selected
        info("changed_model")

    for action in ((change, posture) if reverse else (posture, change)):
        action()
    call("session/set_model", modelId=SMALL, failure=-32603)
    info("short_context")
    call("session/set_model", modelId="test/absent", failure=-32602)
    info("absent_model")
    check(call("_aster/session/prompt_status/v1", promptId=f"unknown-{case}") ==
          dict(completion=None, sessionState="idle", activePromptId=None, durableState="idle"), "prompt_status")
    return dict(arm=arm, case=case, spec=spec, limits=limits, failed=failures, trace=trace)


def measure(binaries, out, size):
    out.mkdir(parents=True)
    def identity():
        return dict(arms={k:sha(v) for k,v in binaries.items()}, runner=sha(Path(__file__)),
                    peer=sha(Path(__file__).with_name("session_contracts.py")))
    inputs = identity()
    seq = cases()[:size]
    manifest = dict(schema="aster.k.state.v1", seed=SEED, batch=BATCH, cases=len(seq),
                    live=False, release_eligible=False, **inputs)
    dump(out / "manifest.json", manifest)
    raw = out / "trials.jsonl"
    fail = {k:Counter() for k in binaries}
    ok = Counter()
    timing = {k:[] for k in binaries}
    mismatch = Counter()
    same = 0
    with raw.open("x", encoding="utf8") as log:
        for j in range(0, len(seq), BATCH):
            batch = seq[j:j+BATCH]
            limits = {FIRST:128000, WIDE:12288 + 13781*(j//BATCH), SMALL:12287 - j}
            pairs = {}
            for arm in ("AB" if j//BATCH % 2 == 0 else "BA"):
                seen = set()
                with tempfile.TemporaryDirectory() as tmp:
                    with Peer(binaries[arm], Path(tmp), acl=acl(limits[WIDE], limits[SMALL])) as peer:
                        pairs[arm] = [run_case(peer, n, spec, limits, arm, seen) for n, spec in enumerate(batch, j)]
                for row in pairs[arm]:
                    print(json.dumps(row, ensure_ascii=False, separators=(",", ":")), file=log)
                    fail[arm].update(row["failed"])
                    ok[arm] += not row["failed"]
                    timing[arm].extend(step["ms"] for step in row["trace"])
            for a,b in zip(pairs["A"], pairs["B"]):
                paths = []
                for left, right in zip(a["trace"], b["trace"]):
                    if left["method"] != right["method"] or left["params"] != right["params"]:
                        raise ValueError("different_inputs")
                    paths.extend(different(left["reply"], right["reply"], left["method"]))
                if len(a["trace"]) != len(b["trace"]):
                    raise ValueError("short_trace")
                same += not paths
                mismatch.update(paths)
            log.flush()
            print(j + len(batch), ok, mismatch.most_common(3), flush=True)
    if identity() != inputs:
        raise ValueError("changed_binary_or_source")
    arms = {k:dict(total=len(seq), passed=ok[k], failures=fail[k], messages=len(timing[k]),
                   latency_ms=distribution(timing[k])) for k in binaries}
    report = dict(**manifest, trials=sha(raw), results=arms, identical=same, differences=mismatch,
                  state_machine_passed=all(ok[k] == len(seq) for k in binaries),
                  identical_contracts=same == len(seq))
    dump(out / "report.json", report)
    return report["state_machine_passed"] and report["identical_contracts"]


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--baseline", type=Path, required=True)
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--size", type=int, choices=(16, 512), default=512)
    args = parser.parse_args()
    raise SystemExit(int(not measure({"A":args.baseline.resolve(), "B":args.candidate.resolve()}, args.out, args.size)))
