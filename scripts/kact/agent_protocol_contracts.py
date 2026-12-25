"""Paired wire admissions and canonical digests for the headless Agent protocol."""
from collections import Counter
from hashlib import sha256
import json
from pathlib import Path
from uuid import UUID

from agent_release_contracts import digest, probe, run_contracts
from candidate import dump
from toolchain import sha


def pin(i):
    return dict(modelId=str(UUID(int=i)), modelRevisionId=str(UUID(int=i + 1)),
                alias=f"M{i}", profileDigest=digest(str(i)))


def cases():
    def sample(action, name, valid, **fields):
        return f"{action}/{name}", dict(command=dict(action=action, request=dict(request, **fields))), valid

    for action, field, value, limit in (("start", "prompt", "试验", 65536),
                                        ("cancel", "reason", "cancel", 1024),
                                        ("recover", "checkpoint_run_id", "previous", 256)):
        identity = dict(schema="aster.code.agent-run-identity.v1", protocol="aster.code.agent.v1",
                        agent_release_identity=digest("artifact"), session_id="session", run_id="run")
        request = dict(schema=f"aster.code.agent-run-{action}.v1", identity=identity, request_id="request")
        request[field] = value
        for i in range(80):
            label = f'代码-{i}"\\'
            yield sample(action, f"unicode-{i}", True, request_id=label,
                         identity=dict(identity, run_id=label), **{field: "a" + label})
            yield sample(action, f"invalid-{i}", False,
                         identity=dict(identity, agent_release_identity=digest(str(i))[:7+i%64] + "Z"
                                       + digest(str(i))[8+i%64:]))
        for key, size in [(field, limit), ("request_id", 256), ("run_id", 256), ("session_id", 256)]:
            for n, data in enumerate(["", " ", None, 3, {}, [], True, "\x00a", "x"*(size+1),
                                      "字"*(size//3+1), "x"*size, "a\nb", "a\rb"]):
                edit = {key: data}
                if key in identity:
                    edit = dict(identity=dict(identity, **edit))
                yield sample(action, f"{key}-{n}", n == 10 or (key == "prompt" and n > 10), **edit)
        yield sample(action, "foreign", False, identity=dict(identity, protocol="aster.code.agent.v2"))
        yield sample(action, "extra", False, extra=1)
        yield sample(action, "version", False, schema=request["schema"]+"0")
    yield sample("recover", "same-run", False, checkpoint_run_id="run")
    request = dict(schema="aster.code.agent-run-start.v1", identity=identity, request_id="r", prompt="go")
    pins = [pin(i) for i in range(1, 130)]
    for i, models in enumerate([None, [], pins[:128], pins, [pin(0)], [pin(2), pin(1)],
                                [pin(1), pin(1)], {}, 1, "bad", [dict(pin(1), extra=True)]]):
        yield sample("start", f"models-{i}", i < 3, models=models)
    for key, bad in dict(modelId=["", "bad"], modelRevisionId=[str(UUID(int=0))],
                         alias=["a b", "é", "", "x"*129], profileDigest=["bad", digest("x").upper()]).items():
        for i, value in enumerate(bad):
            yield sample("start", f"{key}-{i}", False, models=[dict(pin(1), **{key: value})])


def compare(binaries, out):
    inputs = list(cases())
    data = "".join(json.dumps(row, ensure_ascii=False, sort_keys=True)+"\n" for _, row, _ in inputs).encode()
    checked = {arm: probe(binary, data) for arm, binary in binaries.items()}
    records = []
    for (name, _, valid), a, b in zip(inputs, checked["A"][0], checked["B"][0], strict=True):
        ok = a == b and (a is not None) == valid
        records.append(dict(case=name, expected=valid, A=a, B=b, ok=ok))
    failed = [row["case"] for row in records if not row["ok"]]
    dump(out/"trials.json", records)
    print("Agent protocol", len(inputs), "failed", len(failed), failed[:20], flush=True)
    return dict(schema="aster.k.protocol-parity.v1", total=len(inputs), passed=len(inputs)-len(failed),
                groups=dict(Counter(case.split("/")[0] for case, _, _ in inputs)),
                arms={arm: dict(ms=ms, accepted=sum(x is not None for x in rows))
                      for arm, (rows, ms) in checked.items()}, failed=failed, release_eligible=False,
                inputs_sha256=sha256(data).hexdigest(), trials_sha256=sha(out/"trials.json"),
                binaries={arm: sha(binary) for arm, binary in binaries.items()})



if __name__ == "__main__":
    run_contracts("protocol", Path(__file__), compare, [])
