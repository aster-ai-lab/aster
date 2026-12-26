"""Build-scoped quality gates. Discovery, execution and proof are different facts."""
import argparse
import csv
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

import bombadil
from candidate import dump, source_identity
from quality_external import (ACTIONS, COMMANDS, SPEC, SDK_SCHEMA, TOOL_PROBES, PROFILES,
                              build_sdk, profile_catalog, require)
from session_contracts import Peer
from toolchain import ROOT, TARGET, VERSION, EXE, sha

HERE = Path(__file__).resolve().parent
DRIVER = HERE/"quality_external.py"
HISTORICAL = ROOT/"docs/evidence/code/2026-12-25-k-client-e2e"
RUNS = 3


def original_cases():
    rows = []
    for filename, fields in [("contracts.csv", ("suite", "case")), ("desktop.csv", ("app", "group", "case"))]:
        with (HISTORICAL/filename).open(encoding="utf-8", newline="") as src:
            for row in csv.DictReader(src):
                rows.append(dict(id="/".join(row[k] for k in fields), original_skip=row["K"] == "ignored"))
    require(len({r["id"] for r in rows}) == len(rows) == 304, "changed historical case inventory")
    return rows


class CatalogPeer(Peer):
    """Capture the session-specific menu before the next RPC response."""
    def _read(self):
        self.menus = []
        try:
            for line in self.proc.stdout:
                value = json.loads(line)
                update = value.get("params", {}).get("update", {})
                if update.get("sessionUpdate") == "available_commands_update":
                    self.menus.append([c["name"] for c in update["availableCommands"]])
                self.messages.put(value)
        finally:
            self.messages.put(None)


def catalog(acp):
    with tempfile.TemporaryDirectory() as root, CatalogPeer(acp, Path(root).resolve()) as peer:
        session = peer.rpc("session/new", dict(cwd=str(peer.workspace), mcpServers=[]))["result"]
        request = dict(sessionId=session["sessionId"], operationId="inventory", cwd=str(peer.workspace),
                       schema="aster.acp.session-tooling.v1")
        result = peer.rpc("_aster/session/tooling/v1", request)["result"]
        require(result["sessionId"] == request["sessionId"] and peer.menus, "missing live catalog")
        commands = sorted(peer.menus[-1])
        tools = sorted(tool["name"] for tool in result["tools"])
        require(commands == sorted(COMMANDS), "slash command drift: " + str(commands))
        from command_contracts import TOOLS
        require(tools == sorted(TOOLS), "tool catalog drift: " + str(tools))
        return dict(commands=commands, tools=tools, modes=[m["id"] for m in session["modes"]["availableModes"]])


def inputs(domain, binary):
    digest = source_identity()[1]
    if domain in ("acp", "tools", "effects", "catalog"):
        identity = subprocess.check_output([binary, "--build-id"], text=True, timeout=15).strip()
        if identity.startswith("aster-cli-pair-v1:"):
            from live_cli import identity as paired
            require(paired(binary.with_name("aster"+EXE))["acp_sha256"] == sha(binary), "pair mismatch")
            require(json.loads((binary.parent.parent/"cli-input.json").read_bytes())["k_digest"] == digest,
                    "pair source mismatch")
        else:
            require(identity in {f"{tag}:{digest}:{TARGET}" for tag in ("aster-k-acp-v1", "aster-k-candidate-v1")},
                    "wrong candidate")
    else:
        build = json.loads((binary.parent/"build.json").read_bytes())
        require(build["binary"] == sha(binary) and build["k_sources"] == digest and
                all(sha(ROOT/name) == pin for name, pin in build["probes"].items()), "SDK source mismatch")
    return dict(domain=domain, k_sources=digest, compiler=VERSION, binary=sha(binary), release_eligible=False,
                harness={p.name: sha(p) for p in (DRIVER, SPEC, TOOL_PROBES, HERE/"quality.py", HERE/"command_contracts.py",
                         HERE/"session_contracts.py", HERE/"interrupted_followup.py", HERE/"bombadil.py",
                         HERE/"sdk_live.py", HERE/"sdk_schema.py", HERE/"live_features.py",
                         HERE/"tool_contracts.py", HERE/"yolo_replay.py")})


def inventory(acp, sdk):
    before = [inputs("acp", acp), inputs("sdk", sdk)]
    items = catalog(acp)
    items["profiles"] = {name: profile_catalog(acp, name) for name in PROFILES}
    from sdk_schema import declarations
    sdk_rows = json.loads(subprocess.check_output([sdk, "inventory"], timeout=20))
    require(declarations(sdk_rows) == SDK_SCHEMA.read_text(encoding="utf-8"), "SDK descriptor drift")
    operations = {c["id"]: c["operations"] for c in sdk_rows["capabilities"]}
    require(before == [inputs("acp", acp), inputs("sdk", sdk)], "inventory input drift")
    return dict(**items, sdk=operations, historical=original_cases(), builds=before, release_eligible=False)


def check_trace(records, actions, order):
    require(len(records) == len(actions) + 1, "missing states")
    remaining = list(actions)
    for i, record in enumerate(records):
        meta = record["metadata"]
        action = order[i-1] if i else None
        if i:
            remaining.remove(action)
        require(record["index"] == i and meta["action"] == action and meta["violations"] == [] and
                meta["state"] == dict(total=len(actions), passed=order[:i], remaining=remaining),
                "trace does not match the driver")


def check_run(directory, domain, binary, n, engine):
    trace = directory/f"{n}.trace"
    receipt = directory/f"{n}.json"
    row = json.loads(receipt.read_bytes())
    require(row["domain"] == domain and row["release_eligible"] is False and row["binary"] == sha(binary)
            and sorted(row["passed"]) == sorted(ACTIONS[domain]), "missing or duplicate actions")
    require(trace.is_file() and 0 < trace.stat().st_size <= 1024*1024 and not trace.is_symlink(), "bad trace")
    decoded = subprocess.run([engine, "trace", "--json", trace], capture_output=True, timeout=30,
                             env=dict(os.environ, RUST_LOG="warn"), check=True)
    require(not decoded.stderr, "incomplete trace")
    check_trace([json.loads(line) for line in decoded.stdout.splitlines()], ACTIONS[domain], row["passed"])
    return dict(receipt=sha(receipt), trace=sha(trace), count=len(row["passed"]))


def external(domain, binary, directory, audit):
    engine = bombadil.install()
    start = dict(**inputs(domain, binary), bombadil=sha(engine))
    if not audit:
        directory.mkdir(parents=True, mode=0o700)
    runs = []
    for n in range(RUNS):
        if not audit:
            cmd = [engine, "external", "test", "--specification", SPEC, "--exit-on-violation",
                   "--time-limit", "45s", "--output-path", directory/f"{n}.trace",
                   "--", sys.executable, DRIVER, domain, binary, directory/f"{n}.json"]
            with (directory/f"{n}.log").open("xb") as log:
                subprocess.run(cmd, check=True, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT, timeout=100)
        runs.append(check_run(directory, domain, binary, n, engine))
    require(len({r["trace"] for r in runs}) == RUNS, "reused trace")
    report = dict(**start, runs=runs)
    require(start == dict(**inputs(domain, binary), bombadil=sha(engine)), "input drift")
    if audit:
        require(report == json.loads((directory/"report.json").read_bytes()), "changed receipt")
    else:
        dump(directory/"report.json", report)
    print(domain, len(runs), "runs", sum(r["count"] for r in runs), "actions")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["acp", "sdk", "inventory", "audit"])
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--acp", type=Path)
    args = parser.parse_args()
    out = args.out.resolve()
    sdk = out/"sdk"/("sdk-probe" + EXE)
    if args.action in ("sdk", "inventory") and not sdk.exists():
        sdk.parent.mkdir(parents=True)
        build_sdk(sdk.parent)
    if args.action == "sdk":
        external("sdk", sdk, out/"external-sdk", False)
        return
    if not args.acp:
        parser.error("--acp required")
    acp = args.acp.resolve(strict=True)
    if args.action == "inventory":
        data = inventory(acp, sdk)
        dump(out/"feature-inventory.json", data)
        print(len(data["historical"]), "historical cases,", len(data["commands"]), "commands,",
              len(data["tools"]), "tools,", len(data["sdk"]), "SDK capabilities")
    else:
        for domain in ("acp", "tools", "effects", "catalog"):
            external(domain, acp, out/("external-" + domain), args.action == "audit")
        if args.action == "audit":
            external("sdk", sdk, out/"external-sdk", True)
            require(inventory(acp, sdk) == json.loads((out/"feature-inventory.json").read_bytes()),
                    "changed inventory")


if __name__ == "__main__":
    main()
