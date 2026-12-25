"""Differential ACL and model-menu checks through two unmodified ACP processes.

No provider traffic. Every trial also checks expected transitions against the
input, so matching errors on both arms never count as success.
"""
import argparse
from collections import Counter
from dataclasses import asdict, dataclass
from hashlib import sha256
from itertools import product
import json
from pathlib import Path
import tempfile
import uuid

from candidate import dump
from session_contracts import Peer
from toolchain import sha


PROFILES = {
    "minimal": "",
    "context": "limit = { context = 32768, output = 4096 }",
    "attachment": "attachment = true limit = { context = 131072, output = 8192 }",
    "effort": 'reasoning_control = { mode = "effort", levels = ["low","high"] }',
    "preferred": ('limit = { context = 16384, output = 1024 } '
                  'reasoning_control = { mode = "effort", levels = ["none","low","high"], default_level = "low" }'),
}
LABELS = ("", "生成与校对", "R&D 🪐", 'Build "Alpha"')
SOURCES = ("file", "overlay", "two_layers", "workspace", "explicit")
LAUNCH = ("default", "configured", "desktop", "model")
SECRET = "synthetic-credential-do-not-return"
MODEL = "fixture/first"
OTHER = "fixture/second"


@dataclass(frozen=True)
class Config:
    profile: str
    label: str
    source: str
    launch: str

    def setup(self, root):
        label = 'name = ' + json.dumps(self.label, ensure_ascii=False) if self.label else ""
        header = f'default_model = "{MODEL}"\n'
        declarations = (
            'providers "fixture" {\n  protocol = "openai"\n'
            f'  api_key = "{SECRET}"\n  base_url = "http://127.0.0.1:9/v1"\n'
            f'  models "first" {{ {label} {PROFILES[self.profile]} }}\n'
            '  models "second" { name = "Second" }\n}\n')
        base, flags = header + declarations, []
        if self.source == "overlay":
            base = declarations
            overlay = root / "preferred.acl"
            overlay.write_text(header, encoding="utf-8")
            flags.extend(("--config-overlay", overlay))
        elif self.source == "two_layers":
            base = f'default_model = "{OTHER}"\n' + declarations
            for i, value in enumerate((OTHER, MODEL)):
                overlay = root / f"preferred-{i}.acl"
                overlay.write_text(f'default_model = "{value}"\n', encoding="utf-8")
                flags.extend(("--config-overlay", overlay))
        elif self.source in ("workspace", "explicit"):
            local = root / "workspace" / ".aster"
            local.mkdir(parents=True)
            (local.parent / "shared").mkdir()
            (local.parent / "external").symlink_to(root, target_is_directory=True)
            (local / "config.acl").write_text(
                'providers "bad" { api_key="untrusted" base_url="http://127.0.0.1:9" models "fake" {} }\n'
                'skill_dirs = ["shared", "../home", "external"]\nagent_dirs = ["missing"]\n',
                encoding="utf-8")
        if self.launch in ("configured", "desktop"):
            flags.append("--configured-models-only")
        if self.launch == "desktop":
            flags.append("--desktop-catalog")
        elif self.launch == "model":
            flags.extend(("--model", OTHER))
        return base, flags


def canonical(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False)


def digest(value):
    return sha256(canonical(value).encode()).hexdigest()


def compare_fields(a, b, prefix=""):
    if type(a) is not type(b):
        yield prefix
    elif isinstance(a, dict):
        for k in sorted(a.keys() | b.keys()):
            if k not in a or k not in b:
                yield f"{prefix}/{k}"
            else:
                yield from compare_fields(a[k], b[k], f"{prefix}/{k}")
    elif isinstance(a, list):
        if len(a) != len(b):
            yield prefix + "/length"
        for i, (x, y) in enumerate(zip(a, b)):
            yield from compare_fields(x, y, f"{prefix}/{i}")
    elif a != b:
        yield prefix


def trial(binary, case, root):
    source, flags = case.setup(root)
    peer = Peer(binary, root, flags=flags, acl=source, user_layer=case.source == "workspace")
    records, failures, details, ids = {}, [], {}, set()

    def check(name, ok):
        if not ok:
            failures.append(name)

    def call(tag, method, expected_error=None, **params):
        reply = peer.rpc(method, params)
        check(tag + ".envelope", reply.get("jsonrpc") == "2.0" and reply.get("id") == peer.request)
        if SECRET in canonical(reply) or "untrusted" in canonical(reply):
            raise ValueError("Credential or workspace marker returned")
        check(tag + ".status", ("result" in reply and "error" not in reply) if expected_error is None else
              ("result" not in reply and reply.get("error", {}).get("code") == expected_error))
        records[tag] = reply
        return reply.get("result", {})

    def open_session(tag, model):
        data = call(tag, "session/new", cwd=str(peer.workspace), mcpServers=[])
        sid = data.get("sessionId", "")
        check(tag + ".unique_id", sid not in ids and str(uuid.UUID(sid)) == sid)
        ids.add(sid)
        data["sessionId"] = "$unique"
        check(tag + ".model", data["models"]["currentModelId"] == model)
        options = data["configOptions"][0]
        check(tag + ".options", options["currentValue"] == model and
              options["options"] == [{"value": item["modelId"], "name": item["name"]}
                                      for item in data["models"]["availableModels"]])
        # Keep the literal separately. K never advertises host isolation.
        for mode in data["modes"]["availableModes"]:
            if mode["id"] == "auto":
                text = mode["description"]
                details["auto_description"] = text
                check(tag + ".posture", "approval" in text.lower() and "network" in text.lower())
                mode["description"] = "$auto_description"
        return sid

    try:
        meta = call("initialize", "initialize", protocolVersion=1, clientCapabilities={})["_meta"]
        details["agent_version"] = meta.pop("agentVersion")
        check("initialize.identity", bool(details["agent_version"]) and meta["asterCode"] is True)
        check("initialize.workspace", meta["currentWorkingDirectory"] == str(peer.workspace))
        meta["currentWorkingDirectory"] = "$workspace"
        models = meta["modelState"]
        initial = OTHER if case.launch == "model" else MODEL
        check("initialize.current", models["currentModelId"] == initial)
        check("initialize.ids", [m["modelId"] for m in models["availableModels"]] == [MODEL, OTHER])
        check("initialize.label", models["availableModels"][0]["name"] == "fixture/" + (case.label or "first"))
        if case.source == "workspace":
            check("initialize.withheld", "providers" in meta["aster"]["withheldBlocks"])
            check("initialize.dropped", meta["aster"]["droppedDirs"] == ["../home", "external", "missing"])
        elif case.source == "explicit":
            check("initialize.explicit", not meta["aster"]["withheldBlocks"] and not meta["aster"]["droppedDirs"])
        check("catalog.initial", call("list", "_aster/models/list")["result"] == models)
        sid = open_session("session", initial)
        supported = case.profile in ("effort", "preferred")
        effort = {"reasoningEffort": "high"}
        result = call("select", "session/set_model", None if supported else -32602,
                      sessionId=sid, modelId=MODEL, _meta=effort)
        if supported:
            check("select.effort", result.get("_meta", {}).get("reasoningEffort") == "high")
        call("invalid_effort", "session/set_model", -32602, sessionId=sid,
             modelId=OTHER, _meta={"reasoningEffort": "unrecognized"})
        previous = call("after_error", "_aster/models/list")["result"]
        check("unmodified", previous["currentModelId"] == (MODEL if supported else initial))
        result = call("preserve", "session/set_model", sessionId=sid, modelId=MODEL, _meta={"reasoningEffort": None})
        check("preserve.effort", result["_meta"]["reasoningEffort"] == ("high" if supported else "default"))
        result = call("fallback", "session/set_model", sessionId=sid, modelId=OTHER)
        check("fallback.effort", result["_meta"]["reasoningEffort"] == "default")
        call("unknown", "session/set_model", -32602, sessionId=sid, modelId="fixture/missing")
        call("unknown_option", "session/set_config_option", -32602, sessionId=sid, configId="missing", value=OTHER)
        result = call("option", "session/set_config_option", sessionId=sid, configId="model",
                      value=MODEL, _meta={"reasoningEffort": "default"})
        check("option.current", result["configOptions"][0]["currentValue"] == MODEL)
        open_session("next_session", MODEL)
    except Exception as exc:
        failures.append("exception." + type(exc).__name__)
    finally:
        try:
            peer.close()
        except Exception as exc:
            failures.append("exit." + type(exc).__name__)
    return records, failures, details


def measure(inputs):
    ordinal, case, arms = inputs
    snapshots, failures, details, hashes = {}, {}, {}, {}
    for arm in (("A", "B") if ordinal % 2 == 0 else ("B", "A")):
        with tempfile.TemporaryDirectory(prefix="aster-acl-") as tmp:
            data, errors, literal = trial(arms[arm], case, Path(tmp).resolve())
            snapshots[arm] = data
            failures[arm] = errors
            details[arm] = literal
            hashes[arm] = {name: digest(record) for name, record in data.items()}
    diff = list(compare_fields(snapshots["A"], snapshots["B"]))
    paired = set(hashes["A"]) & set(hashes["B"])
    equal = sum(hashes["A"][name] == hashes["B"][name] for name in paired)
    ok = not any(failures.values()) and not diff and len(paired) == 12
    return (dict(id=ordinal, config=asdict(case), passed=ok, differences=diff, failures=failures,
                 details=details, compared=len(paired), equal=equal, hashes=hashes),
            None if ok else snapshots)


def main():
    from concurrent.futures import ThreadPoolExecutor
    parser = argparse.ArgumentParser()
    parser.add_argument("--baseline", type=Path, required=True)
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--jobs", type=int, default=2, choices=range(1, 5))
    parser.add_argument("--smoke", action="store_true")
    args = parser.parse_args()
    arms = {"A": args.baseline.resolve(strict=True), "B": args.candidate.resolve(strict=True)}
    binaries = {arm: sha(path) for arm, path in arms.items()}
    if len(set(binaries.values())) != 2:
        parser.error("The two arms must be distinct")
    cases = [Config(*values) for values in product(PROFILES, LABELS, SOURCES, LAUNCH)]
    if args.smoke:
        cases = [Config(profile, LABELS[i % len(LABELS)], SOURCES[(i+j) % len(SOURCES)], LAUNCH[(i+j) % 4])
                 for i, profile in enumerate(PROFILES) for j in range(2)]
    out = args.out
    out.mkdir(exist_ok=False, parents=True)
    dump(out / "manifest.json", dict(schema="aster.k.acl.v1", binaries=binaries, model=False,
                                    stimuli=digest([asdict(c) for c in cases]), expected_pairs=len(cases),
                                    scripts={name: sha(Path(__file__).with_name(name))
                                             for name in ("config_contracts.py", "session_contracts.py")}))
    tasks = [(i, c, arms) for i, c in enumerate(cases)]
    passed = pairs = equal = 0
    errors, differences = Counter(), Counter()
    with (out / "trials.jsonl").open("w", encoding="utf-8") as f, ThreadPoolExecutor(args.jobs) as pool:
        for row, snapshots in pool.map(measure, tasks):
            f.write(canonical(row) + "\n")
            f.flush()
            passed += row["passed"]
            pairs += row["compared"]
            equal += row["equal"]
            if snapshots is not None:
                dump(out / f"failure-{row['id']}.json", snapshots)
                errors.update(f"{arm}/{e}" for arm, failures in row["failures"].items() for e in failures)
                differences.update(row["differences"])
            if row["id"] % 25 == 0:
                print(row["id"] + 1, passed, errors.most_common(2), differences.most_common(2), flush=True)
    if any(sha(path) != binaries[arm] for arm, path in arms.items()):
        raise RuntimeError("Binary changed")
    result = dict(cases=len(cases), passed=passed, compared_rpc=pairs, equivalent_rpc=equal, errors=errors,
                  differences=differences, trials=sha(out / "trials.jsonl"), manifest=sha(out / "manifest.json"),
                  normalized=["workspace", "validated UUID", "agent version", "auto-mode display text"],
                  release_eligible=False)
    dump(out / "summary.json", result)
    print(canonical(result)[:1000])
    if passed != len(cases):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
