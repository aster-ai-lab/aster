"""Loopback sessions for the existing SDK harness. No provider account is required."""
import base64
from collections import Counter
import hashlib
from http.server import ThreadingHTTPServer
import io
import json
import os
import secrets
import subprocess
from threading import Thread

import live_features
import sdk_live as sdk
from candidate import dump
from interrupted_followup import Model
from quality_external import require
from tool_contracts import Playback, Spec
from toolchain import ROOT

WORKERS = ("worker", "worker_fanout")
RETENTION = {"memory_sse": -5, "memory_array": -2, "memory_empty": 1, "supported": 1, "unsupported": 1}
SCENARIOS = ("batch", "agent_release", "web_budget", "program", "package", "attachment", "runtime",
             *sdk.LANES, "steer_allow", "steer_deferred", "interrupt", "retrieval", *WORKERS, *RETENTION)
ASSET = ROOT / "crates/code/fixtures/agent-release-contract/.aster/asset.acl"
WORKER = "You are the parcel-reader worker. The exact alphanumeric parcel code is "
HARBOR = "You are the harbor-reader worker. Your alphanumeric harbor tag is "
NOTE = "Evergreen manifests are preferred for all compilation work in this project."
ITEM = dict(content=NOTE, memory_type="semantic", source="preference", scope="workspace",
            importance=.88, confidence=.95, tags=["evergreen"], evidence="I prefer Evergreen manifests before compiling.",
            reason="Stable workspace build policy explicitly requested by the user.")


def challenge(messages):
    matches = []
    for msg in messages:
        body = msg["content"]
        if msg["role"] in ("system", "developer") and isinstance(body, str):
            for prefix in (WORKER, HARBOR):
                if prefix in body:
                    marker = body.split(prefix, 1)[1].split(".", 1)[0]
                    require(marker.isascii() and marker.isalnum(), "malformed worker challenge")
                    matches.append(marker)
    require(len(matches) <= 1, "sibling challenge exposed")
    return matches[0] if matches else None


class Observe(Model):
    """Respond only to the expected synthetic turn, worker, or retention request."""
    def do_POST(self):
        size = int(self.headers.get("Content-Length", "-1"))
        if self.path != "/v1/chat/completions" or not 0 < size <= 8388608:
            return self.send_error(400)
        raw = self.rfile.read(size)
        self.rfile = io.BytesIO(raw)
        request = json.loads(raw)
        messages = request["messages"]
        stream = request.get("stream", False)
        state = self.server
        case = state.case
        marker = challenge(messages)
        payload = dict(role="assistant")
        stop = "stop"
        if not stream and messages[0]["role"] == "system" and 'Return one JSON object with an "items" array.' in messages[0]["content"]:
            state.events.append("retention")
            if case == "memory_sse":
                return Model.do_POST(self)
            if case == "memory_array":
                return Playback.do_POST(self)
            items = []
            if case in ("supported", "unsupported") and state.events.count("retention") == 1:
                require(ITEM["evidence"] in messages[-1]["content"], "missing retention source")
                items.append(ITEM if case == "supported" else dict(ITEM, evidence="Missing from both turns."))
            payload["content"] = json.dumps(dict(items=items))
        elif marker is not None:
            require(case in WORKERS and state.prompt not in json.dumps(messages), "worker shared parent prompt")
            state.events.append("child")
            state.replies.append(marker)
            payload["content"] = marker
        elif stream and case in WORKERS:
            if "read" not in state.events:
                require(state.prompt in json.dumps(messages) and state.code not in json.dumps(messages),
                        "early parent disclosure")
                require(any(t["function"]["name"] == "read" for t in request["tools"]), "missing read")
                state.events.append("read")
                payload["tool_calls"] = [dict(index=0, id="call_read", type="function",
                    function=dict(name="read", arguments='{"file_path":"data/result.txt"}'))]
                stop = "tool_calls"
            else:
                if "followup" not in state.events:
                    evidence = [m["content"] for m in messages if m["role"] == "tool"]
                    require(len(evidence) == 1 and state.code in evidence[0], "missing read result")
                require(state.code in json.dumps(messages), "follow-up lost marker")
                payload["content"] = state.code
                state.events.append("followup")
        elif stream:
            state.events.append("turn")
            state.turns.append(messages)
            return Model.do_POST(self)
        else:
            return self.send_error(400)
        usage = dict(prompt_tokens=64, completion_tokens=16, total_tokens=80)
        if stream:
            frames = [dict(choices=[dict(index=0, delta=payload)]),
                      dict(choices=[dict(index=0, delta={}, finish_reason=stop)]),
                      dict(choices=[], usage=usage)]
            data = ("".join("data: " + json.dumps(f) + "\n\n" for f in frames) + "data: [DONE]\n\n").encode()
        else:
            data = json.dumps(dict(id="echo", object="chat.completion", usage=usage,
                                   choices=[dict(index=0, finish_reason=stop, message=payload)])).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream" if stream else "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def environment(root):
    env = {k: os.environ[k] for k in ("PATH", "WINDIR", "SystemRoot") if k in os.environ}
    return dict(env, HOME=str(root), USERPROFILE=str(root), TMPDIR=str(root), TMP=str(root), TEMP=str(root),
                ASTER_HOME=str(root/".aster"), ASTER_STATE_HOME=str(root/"state"), ASTER_CONFIG=str(root/"test.acl"),
                GIT_CEILING_DIRECTORIES=str(root), GIT_CONFIG_NOSYSTEM="1",
                CLANG_MODULE_CACHE_PATH=str(root/"clangcache"), XDG_CACHE_HOME=str(root/"cache"))


def prepare(case, root, work, code, prompt):
    def save(name, text):
        (root/name).write_text(text, encoding="utf-8")

    save("fixture.txt", code)
    save("prompt.txt", prompt)
    save("followup.txt", sdk.DEFERRED if case == "steer_deferred" else sdk.FOLLOWUP)
    data = work/"data"
    data.mkdir()
    if case in sdk.PROBES:
        save(data/"source.txt", "code=" + code + "\n")
        if case == "batch":
            save(data/"tag.txt", "code=Harbor85\n")
            args = dict(invocations=[dict(id=n, tool="read", step=1, args=dict(file_path=f"data/{n}.txt"))
                                     for n in ("source", "tag")])
        elif case == "program":
            args = dict(type="script", source=live_features.PROGRAM_FILES["program_read"],
                        inputs={"path": "data/source.txt"}, allowed_tools=["read"])
        elif case == "agent_release":
            (root / "asset.acl").write_bytes(ASSET.read_bytes())
            args = dict(artifact="sha256:"+"7"*64, uri="urn:aster:builder:"+code,
                        builder="sha256:"+"8"*64, source="sha256:"+"9"*64)
        else:
            require(case == "web_budget", "unexpected workspace action")
            low = live_features.SEARCH_TASKS["web_invalid_budget"]
            require(low["full_text_bytes"] == 7, "changed search budget fixture")
            args = dict(low=low, high=dict(low, full_text_bytes=32769))
        (root/"args.json").write_text(json.dumps(args, separators=(",", ":")), encoding="utf-8")
    elif case == "package":
        sdk.handbook(root, code)
    elif case == "attachment":
        image = base64.b64encode(live_features.color_fixture("image_paste")).decode("ascii")
        dump(root/"parts.json", [dict(type="text", text=prompt), dict(type="image", mimeType="image/png", data=image)])
    elif case == "runtime":
        sdk.projection(root, code)
        return Spec(case, "use_tool_research_convert_0123456789abcdef", dict(argv=["--input", "parcel.txt"]))
    elif case in sdk.LANES:
        save(data/"info.txt", "code=" + (code if case == "hybrid" else "LocalDecoy388") + "\n")
        return Spec(case, "read", dict(file_path="data/info.txt"))
    elif case in sdk.CONTROLS:
        save("control.txt", sdk.task("context_alnum", code) if case in sdk.STEERS else sdk.APPROVAL)
        return Spec(case, "write", dict(file_path="held.txt", content="test"))
    elif case == "retrieval":
        save(data/"dispatch.rs", f'pub const REDWOOD_PARCEL: &str = "{code}";\n')
        save(data/"other.rs", 'pub const BLUE_VEHICLE: &str = "Cobalt7";\n')
    elif case in RETENTION:
        save("followup.txt", "Which Evergreen manifests preference applies when compiling?")
    elif case in WORKERS:
        save("role.txt", WORKER + code + ". Return only the parcel code, without tools.")
        tasks = [dict(agent="parcel-reader", description="read parcel marker",
                      prompt="Return only the case-sensitive parcel code from your instructions. No tools.")]
        if case == "worker_fanout":
            save("harbor.txt", HARBOR + "Harbor85. Return the exact tag without other text or tools.")
            tasks.append(dict(agent="harbor-reader", description="read harbor marker",
                              prompt="Return only the case-sensitive harbor tag from your instructions. No tools."))
        save("tasks.json", json.dumps(tasks, separators=(",", ":")))


def check(case, row, server, work):
    code = server.code
    data = work/"data"
    require(row["same_id"] and row["closed"] and row["duplicate_rejected"] and
            row["before"] == row["restored"] and row["after"] == row["before"] + 2 and
            row["event_count"] > 0 and row["first"] == row["streamed"], "incomplete SDK session")
    if case in sdk.PROBES:
        prefix = {"agent_release": "published_image_changed=true exact_provenance_bound=true verified=true\n",
                  "web_budget": sdk.BUDGET_ERROR + "\n"}.get(case, "")
        source = f"code={code}\n"
        require(row["workspace_probe"] == 7 and row["messages_added"] == 0 and
                (data/"result.txt").read_bytes() == (prefix + source).encode() and
                (data/"source.txt").read_bytes() == source.encode(), "direct result mismatch")
    if server.active:
        require(server.available and server.sent > 1, "tool call not executed")
    if case == "runtime":
        require(row["projected"] and row["host_dispatches"] == 1 and any(code in s for s in server.outputs),
                "missing projected tool response")
    elif case in sdk.LANES:
        content = "code=" + (code if case == "hybrid" else "LocalDecoy388") + "\n"
        require(row["lane_ready"] and row["lane_idle"] and row["pool_present"] and
                row["usage_recorded"] == row["provider_calls"] == 3 and row["routed"] is (case == "external")
                and row["hybrid_event"] is (case == "hybrid") and (data/"info.txt").read_bytes() == content.encode()
                and any(code in s for s in server.outputs), "lane lifecycle mismatch")
    elif case in sdk.CONTROLS:
        require(all(row[k] is True for k in ("active", "stale", "targeted", "accepted", "idle", "pending", "applied"))
                and row["tool_active"] is False and row["executing"] is (case in sdk.ALLOWED), "control lifecycle")
        if case in sdk.STEERS:
            require(row["repeated"] and row["confirmed"] and row["committed"] == row["replayed"] == 1, "steer replay")
        if case in sdk.ALLOWED:
            require((work/"held.txt").read_bytes() == b"test", "expected write")
        else:
            require(not (work/"held.txt").exists(), "unexpected write")
        if case == "steer_deferred":
            require(row["first"] == "denied", "deferred tool was not denied")
    elif case == "retrieval":
        require(row["coverage_bps"] == 10000 and row["vector_records"] == 2 and row["semantic_hit"]
                and row["hybrid_hit"] and row["messages_added"] == 0, "incomplete semantic retrieval")
    elif case in WORKERS:
        want = [code] + (["Harbor85"] if case == "worker_fanout" else [])
        require(row["child_count"] == len(want) and row["messages_added"] == 0 and row["second"] == row["first"] == code
                and all(row[k] for k in ("delegated", "child_call_ok", "child_finished", "child_success", "child_output"))
                and Counter(server.replies) == Counter(want) and row["memory1"] == row["memory2"] == 1 and
                server.events == ["child"]*len(want) + ["read", "followup", "retention", "followup", "retention"]
                and all(marker.encode() in (data/"result.txt").read_bytes() for marker in want), "child isolation or receipt")
    elif case in RETENTION or case in ("attachment", "package"):
        require(server.events == ["turn", "retention"]*2 and row["first"] == row["second"] == "done"
                and row["memory1"] == row["memory2"] == RETENTION.get(case, 1), "unexpected extraction")
        first = server.turns[0]
        if case == "attachment":
            witness = "data:image/png;base64," + base64.b64encode(live_features.color_fixture("image_paste")).decode()
            images = [part["image_url"]["url"] for m in first if m["role"] == "user" and isinstance(m["content"], list)
                      for part in m["content"] if part["type"] == "image_url"]
            require(images == [witness], "image transport")
        elif case == "package":
            require(code not in server.prompt and [m["role"] for m in first if code in json.dumps(m["content"])] == ["system"]
                    and all(row[k] for k in ("package_attached", "package_event", "package_stream_event",
                                              "missing_provider", "package_restored")), "package binding")
        else:
            require(row["memory_visible"] and row["memory_restored"] and row["messages_added"] == 0, "memory restore")
            if case in ("supported", "unsupported"):
                stored = any(NOTE.encode() in p.read_bytes() for p in (work/".aster/memory/durable_memory").rglob("*.bin"))
                visible = [NOTE in json.dumps(turn) for turn in server.turns]
                require(stored is (case == "supported") and visible == [False, case == "supported"], "evidence admission")


def exercise(binary, case, root):
    require(case in SCENARIOS, "unknown offline action")
    work = root/"工作区 A"
    work.mkdir()
    env = environment(root)
    code = "Cedar" + str(1000 + secrets.randbelow(9000))
    task = "memory" if case in RETENTION else case
    prompt = "This is a permanent preference. " + ITEM["evidence"] if case in RETENTION else sdk.task(case, code)
    active = prepare(case, root, work, code, prompt)
    with ThreadingHTTPServer(("127.0.0.1", 0), Playback if active else Observe) as server:
        server.phase, server.case, server.code, server.prompt = "done", case, code, prompt
        server.active, server.sent, server.outputs, server.available = active, 0, [], False
        server.events, server.replies, server.turns, server.debug = [], [], [], False
        acl = ('default_model="kimi-03/k3.2-flash"\nproviders "kimi-03" { api_key="synthetic" '
               'base_url="http://127.0.0.1:%d/v1" models "k3.2-flash" {} }\n' % server.server_port)
        if case == "retrieval":
            env["ASTER_EMBEDDING_DIR"] = str(sdk.ASSETS)
            acl += "workspace_retrieval { enabled = true\n local_cpu {}\n}\n"
        (root/"test.acl").write_text(acl, encoding="utf-8")
        Thread(target=server.serve_forever, daemon=True).start()
        try:
            raw = subprocess.check_output([binary, task], cwd=work, env=env, timeout=70)
        finally:
            server.shutdown()
    row = json.loads(raw)
    check(case, row, server, work)
    return hashlib.sha256(raw).hexdigest()
