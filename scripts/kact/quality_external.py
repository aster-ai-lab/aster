"""Bombadil external driver for isolated real K ACP and K SDK processes."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from http.server import ThreadingHTTPServer
from threading import Thread

import command_contracts
from candidate import dump, select_modules, source_identity
from interrupted_followup import Model
from sdk_schema import declarations
from session_contracts import Peer
from toolchain import ROOT, TARGET, EXE, install, sha
from tool_contracts import Playback, Spec, execute
from yolo_replay import Interactive


SPEC = ROOT / "tests/bombadil/backend.ts"
SDK_SCHEMA = ROOT / "k/packages/aster_sdk/sdk_schema.k"
COMMANDS = ("goal", "clear", "compact", "cost", "dream", "flush", "help", "history",
            "mcp", "memory", "model", "tasks", "tools")
ACTIONS = {"acp": (*COMMANDS, "mode", "reject-mode", "scope", "health"),
           "tools": tuple(command_contracts.TOOLS),
           "sdk": ("inventory", "context_alnum", "verification", "artifact", "governance",
                   "direct", "memory", "skill", "mcp")}


def require(condition, message):
    if not condition:
        raise ValueError(message)


MODES = ("default", "plan", "auto", "yolo")
PLAN_HIDDEN = {"background", "bash", "download", "edit", "patch", "scope_close", "scope_next",
               "scope_open", "web_fetch", "web_search", "write", "office_file", "computer_use"}


def profile_catalog(acp, profile):
    import tempfile
    from session_contracts import Peer

    class ProfilePeer(Peer):
        def rpc(self, method, params):
            if method == "initialize" and profile == "computer":
                params = dict(params, _meta={"aster/computerUse": True})
            return super().rpc(method, params)

    host = dict(officeTools=True, scheduledTaskDraft=True, workspaceMemorySearch=True, workspaceWikiSearch=True)
    meta = {} if profile == "base" else dict(asterHost=host, asterStudioDocuments=True)
    extra = set() if profile == "base" else {
        "office_read", "office_file", "draft_scheduled_task", "search_memory", "search_wiki"}
    if profile == "computer":
        extra.add("computer_use")
    with tempfile.TemporaryDirectory() as tmp, ProfilePeer(acp, Path(tmp).resolve()) as peer:
        cwd = str(peer.workspace)
        session = peer.rpc("session/new", dict(cwd=cwd, mcpServers=[], _meta=meta))["result"]
        sid = session["sessionId"]
        require([m["id"] for m in session["modes"]["availableModes"]] == list(MODES), "mode drift")
        catalog = {}
        for mode in MODES:
            require("result" in peer.rpc("session/set_mode", dict(sessionId=sid, modeId=mode)), "mode rejected")
            request = dict(sessionId=sid, cwd=cwd, operationId="profile-"+mode, schema="aster.acp.session-tooling.v1")
            result = peer.rpc("_aster/session/tooling/v1", request)["result"]
            tools = sorted(t["name"] for t in result["tools"])
            expected = set(command_contracts.TOOLS) | extra
            if mode == "plan":
                expected -= PLAN_HIDDEN
            require(result["sessionId"] == sid and result["operationId"] == request["operationId"] and
                    tools == sorted(expected), f"{profile}/{mode} tool inventory changed")
            catalog[mode] = dict(tools=tools, digest=result["capabilityStamp"]["digest"])
        return catalog


TOOL_PROBES = ROOT/"docs/evidence/code/2026-12-26-k-enterprise-quality/replay/positive/positive.py"
FILE_TOOLS = ("edit", "ls", "patch", "read", "search", "write")
PROBES = ("reference", "question", "form", "plan", "count", "object", "shell", "git", "background",
          "batch", "program", "symbols", "navigation", "diagnostic", "search", "scope", "result", "stop",
          "fetch-denied", "download-denied")
PROFILES = ("base", "desktop", "computer")
ACTIONS["effects"] = (*PROBES, *("file-"+name for name in FILE_TOOLS))
ACTIONS["catalog"] = PROFILES


def effect_driver(root):
    import importlib.util
    module = importlib.util.spec_from_file_location("positive", TOOL_PROBES)
    probes = importlib.util.module_from_spec(module)
    module.loader.exec_module(probes)
    probes.TEST = root
    require(tuple(probes.CASES) == PROBES and set(FILE_TOOLS) == probes.FILE_TOOLS and
            {tool for calls in probes.CASES.values() for tool, _ in calls} | set(FILE_TOOLS)
            == set(command_contracts.TOOLS), "tool probe drift")
    return probes


def check_effect(binary, name, probes, server):
    if name in PROBES:
        result = probes.execute(name, binary)
        expected = "rejected" if name.endswith("-denied") else "completed"
        require(result["case"] == name and result["expected"] == expected and
                result["tools"] == [tool for tool, _ in probes.CASES[name]], "effect receipt mismatch")
        return
    from tool_contracts import scenarios, run_group
    spec = next(case for case in scenarios(17) if "file-"+case.tool == name and case.success and not case.decline)
    row, = run_group(binary, server, [spec], "B", False)
    require(row["ok"] and row["status"] == ["completed"], "file effect mismatch "+name)


def build_sdk(out):
    compiler = install()
    sources, digest = source_identity()
    probes = {p.relative_to(ROOT).as_posix(): sha(p) for folder in ("verification", "tests")
              for p in (ROOT/"k"/folder).rglob("*.k")}
    probes.update({p.relative_to(ROOT).as_posix(): sha(p)
                   for p in (ROOT/"k/packages").rglob(".gitignore")})
    binary = out/("sdk-probe" + EXE)
    with tempfile.TemporaryDirectory(dir=out) as tmp:
        for name, checksum in (sources | probes).items():
            if name.startswith("k/"):
                dest = Path(tmp)/name
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(ROOT/name, dest)
                require(sha(dest) == checksum, "SDK input drift")
        project = Path(tmp)/"k"
        lock = select_modules(compiler, project, TARGET, False)
        subprocess.run([compiler, "build", "verification/sdk/main.k", "--debug", "-o", binary],
                       cwd=project, check=True)
    require(digest == source_identity()[1], "SDK source drift")
    dump(out/"build.json", dict(k_sources=digest, compiler=sha(compiler), probes=probes,
                                 target_lock=lock, binary=sha(binary), release_eligible=False))
    return binary


def acp_check(peer, sid, action):
    if action == "health":
        require(peer.rpc("_aster/health", {})["result"]["ok"] is True, action)
    elif action in ("mode", "reject-mode"):
        for mode in (["yolo", "plan", "auto", "default"] if action == "mode" else ["unknown-mode"]):
            row = peer.rpc("session/set_mode", dict(sessionId=sid, modeId=mode))
            require("result" in row if action == "mode" else row["error"]["code"] == -32602, action)
    elif action == "scope":
        params = dict(sessionId=sid, operationId="catalog", schema="aster.acp.session-tooling.v1")
        for path in [peer.workspace, peer.root]:
            row = peer.rpc("_aster/session/tooling/v1", dict(params, cwd=str(path)))
            if path == peer.root:
                require(row["error"]["code"] == -32602, "wrong workspace admitted")
            else:
                require(sorted(t["name"] for t in row["result"]["tools"]) ==
                        sorted(command_contracts.TOOLS), "unexpected catalog")
    else:
        expected = dict(command_contracts.cases(sid))
        expected.update({"/goal": "No goal is set. Use /goal <objective> to start.",
                         "/flush": "No pending memory writes.",
                         "/dream": "No pending memory observations to consolidate."})
        key = "/" + action
        stop, output = command_contracts.prompt(peer, sid, key)
        require(stop == "end_turn" and output == expected[key], "command mismatch " + key)


def sdk_check(binary, action, root):
    if action == "inventory":
        result = json.loads(subprocess.check_output([binary, action], timeout=20))
        require(declarations(result) == SDK_SCHEMA.read_text(encoding="utf-8"), "SDK schema drift")
        return
    work = root/"工作区 A"
    work.mkdir()
    env = {k: os.environ[k] for k in ("PATH", "WINDIR", "SystemRoot") if k in os.environ}
    env.update(HOME=str(root), USERPROFILE=str(root), ASTER_HOME=str(root/".aster"),
               ASTER_STATE_HOME=str(root/"state"), ASTER_CONFIG=str(root/"test.acl"))
    for file, text in [("prompt.txt", "local first"), ("followup.txt", "local second")]:
        (root/file).write_text(text, encoding="utf-8")
    code = "Parcel47"
    if action in ("verification", "artifact", "direct"):
        (work/"data").mkdir()
    if action in ("artifact", "direct", "memory"):
        (root/"fixture.txt").write_bytes(code.encode())
    if action == "skill":
        (root/"inline.md").write_text("---\nname: parcel-lookup\ndescription: Resolve a parcel code\n"
                                      "---\nReturn the parcel code " + code + ".\n", encoding="utf-8")
    if action == "mcp":
        from live_features import mcp_fixture
        mcp_fixture(root, code)
        (root/"mcp.json").write_text(json.dumps(dict(type="stdio", name="lab",
            command=sys.executable, args=[str(root/"sample.py")])), encoding="utf-8")
    if action == "verification":
        from sdk_live import PRESETS
        for name in ("Cargo.toml", "go.mod", "CMakeLists.txt"):
            (work/name).touch()
        (work/"package.json").write_bytes(json.dumps(dict(packageManager="pnpm@10",
            scripts=dict.fromkeys(("lint", "typecheck", "test"), "exit 1"))).encode())
        (work/"pyproject.toml").write_bytes(b"[tool.pytest.ini_options]\n[tool.ruff]\n[tool.mypy]\n")
        (root/"presets.txt").write_bytes(PRESETS.encode())
        (work/"data/parcel.txt").write_bytes(f"code={code}\n".encode())
    if action == "artifact":
        (root/"args.json").write_bytes(b'{"command":"cat data/source.txt"}')
        (work/"data/source.txt").write_bytes(b"abcdefghijklmno\n"*2400 +
            f"code={code}\n".encode() + b"pqrstuvwxyzabcd\n"*2400)
    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as server:
        server.phase = "done"
        Thread(target=server.serve_forever, daemon=True).start()
        (root/"test.acl").write_text('default_model="kimi-03/k3.2-flash"\nproviders "kimi-03" { '
            'api_key="synthetic" base_url="http://127.0.0.1:%d/v1" models "k3.2-flash" {} }\n'
            % server.server_port, encoding="utf-8")
        try:
            row = json.loads(subprocess.check_output([binary, action], cwd=work, env=env, timeout=35))
        finally:
            server.shutdown()
    require(row["same_id"] and row["closed"] and row["duplicate_rejected"] and
            row["before"] == row["restored"] and row["after"] == row["before"] + 2 and
            row["first"] == row["streamed"] == row["second"] == "done", "SDK session mismatch")
    for key in {"verification": ["verified", "verification_restored"],
                "artifact": ["artifact_restored"], "governance": ["guarded", "removed"]}.get(action, []):
        require(row[key] is True, key)
    if action == "artifact":
        require(row["workspace_probe"] == 7 and row["messages_added"] == 0, "artifact mismatch")
    if action == "direct":
        from sdk_live import DIRECT_OPERATIONS
        require(row["direct_mask"] == (1 << len(DIRECT_OPERATIONS)) - 1 and row["messages_added"] == 0,
                "incomplete direct SDK operations")
    if action == "memory":
        require(row["memory_visible"] is True and row["memory_restored"] is True, "recall mismatch")
    if action in ("mcp", "skill"):
        require(row["installed"] is True and row["withdrawn"] is True and row["messages_added"] == 0,
                "extension lifecycle mismatch")
    if action in ("verification", "artifact", "direct"):
        require((work/"data/result.txt").read_bytes() == f"code={code}\n".encode(), "wrong saved result")


# Invalid arguments and absent resources must settle with one paired failure
# and a model-visible error, without mutating the fixture or asking in YOLO.
NEGATIVE = {
    "Skill": dict(skill_name="missing-skill"),
    "ask_user": dict(question=False),
    "ask_user_form": dict(form="{"),
    "background": dict(action="unknown"),
    "bash": dict(command=""),
    "batch": dict(invocations=[]),
    "code_diagnostics": dict(path="sample/missing 甲.ts"),
    "code_navigation": dict(path="sample/missing 甲.ts", operation="definition", line=-1, character=-1),
    "code_symbols": dict(operation="outline", path="sample/missing 甲.ts"),
    "download": dict(url="file:///invalid", file_path="sample/out"),
    "edit": dict(file_path="sample/missing 甲.txt", old_string="x", new_string="y"),
    "generate_object": dict(schema=False),
    "get_task_output": dict(task_id="not-a-task"),
    "git": dict(command="no-such-command"),
    "kill_task": dict(task_id="not-a-task"),
    "ls": dict(path="sample/missing 甲"),
    "output_check": dict(action="no-op"),
    "patch": dict(file_path="sample/missing 甲.txt", diff="bad"),
    "program": dict(type="unknown"),
    "read": dict(file_path="sample/missing 甲.txt"),
    "scope_close": dict(memory="orphan"),
    "scope_next": dict(summary="orphan", memory="orphan"),
    "scope_open": dict(summary=""),
    "search": dict(query="[", mode="grep", path="sample"),
    "task": dict(tasks=[]),
    "update_plan": dict(plan=[dict(step="bad", status="missing")]),
    "web_fetch": dict(url="file:///invalid"),
    "web_search": dict(query="fixture", proxy="invalid"),
    "write": dict(file_path="sample/missing 甲.txt", mode="append", content="x", expected_offset=99),
}


def emit(**data):
    print(json.dumps(data), flush=True)


def drive(domain, binary, receipt):
    from contextlib import ExitStack
    with ExitStack() as stack:
        root = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve()
        if domain == "acp":
            peer = stack.enter_context(Peer(binary, root))
            sid = peer.rpc("session/new", dict(cwd=str(peer.workspace), mcpServers=[]))["result"]["sessionId"]
        elif domain in ("tools", "effects"):
            require(sorted(NEGATIVE) == sorted(ACTIONS["tools"]), "tool negative inventory drift")
            server = stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), Playback))
            server.debug = False
            Thread(target=server.serve_forever, daemon=True).start()
            stack.callback(server.shutdown)
            acl = ('default_model="unused/disabled"\nproviders "unused" { api_key="synthetic" '
                   'base_url="http://127.0.0.1:%d/v1" models "disabled" {} }\n' % server.server_port)
            if domain == "effects":
                probes = effect_driver(root)
            else:
                peer = stack.enter_context(Interactive(binary, root, acl=acl))
                peer.mode = "yolo"
        todo, passed = list(ACTIONS[domain]), []
        emit(type="initialized", name="aster-" + domain, protocol=0, stall_timeout_ms=45000)
        while True:
            emit(type="state", state=dict(remaining=todo, passed=passed, total=len(ACTIONS[domain])))
            event = json.loads(input())
            if event["type"] == "terminate":
                break
            name = event["action"]
            require(event["type"] == "apply_action" and name in todo, "invalid action")
            if domain == "acp":
                acp_check(peer, sid, name)
            elif domain == "catalog":
                profile_catalog(binary, name)
            elif domain == "effects":
                check_effect(binary, name, probes, server)
            elif domain == "tools":
                spec = Spec("negative_" + name, name, NEGATIVE[name], success=False)
                row = execute(peer, server, spec, False)
                require(row["ok"] and row["response_bytes"] > 0, "invalid failure receipt for " + name)
            else:
                directory = root/name
                directory.mkdir()
                sdk_check(binary, name, directory)
            todo.remove(name)
            passed.append(name)
            if not todo:
                dump(receipt, dict(domain=domain, passed=passed, binary=sha(binary), release_eligible=False))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("domain", choices=ACTIONS)
    parser.add_argument("binary", type=Path)
    parser.add_argument("receipt", type=Path)
    args = parser.parse_args()
    drive(args.domain, args.binary.resolve(strict=True), args.receipt)
