"""Paired deterministic tool replay, independent from the paid Kimi tests.

One session per scenario. The loopback server supplies only recorded-format
tool deltas. Grading reads the workspace, ACP events and next provider request.
"""
import argparse
from collections import Counter
from dataclasses import dataclass, field
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import queue
import shutil
import tempfile
import threading
import time

from candidate import dump
from paired_report import distribution
from session_contracts import Peer
from toolchain import sha


@dataclass
class Spec:
    label: str
    tool: str
    args: dict
    files: dict = field(default_factory=dict)
    after: dict = field(default_factory=dict)
    required: tuple = ()
    excluded: tuple = ()
    success: bool = True
    decline: bool = False
    approvals: int = 0


class Playback(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "-1"))
        if self.path != "/v1/chat/completions" or not 0 < n <= 8388608:
            return self.send_error(400)
        request = json.loads(self.rfile.read(n))
        if request.get("stream") and request.get("tools"):
            spec = self.server.active
            if spec is None:
                return self.send_error(409)
            if self.server.sent == 0:
                delta = dict(role="assistant", tool_calls=[dict(index=0, id="call_" + spec.label, type="function",
                             function=dict(name=spec.tool, arguments=json.dumps(spec.args, ensure_ascii=False)))])
                stop = "tool_calls"
                self.server.available = any(t["function"]["name"] == spec.tool for t in request["tools"])
            else:
                delta = dict(content="RECORDED")
                stop = "stop"
                # The host may normalize provider IDs. Check the actual
                # call/response pair from this session after normalization.
                messages = request["messages"]
                ids = {c["id"] for m in messages for c in m.get("tool_calls") or []
                       if c["function"]["name"] == spec.tool}
                self.server.outputs.extend(m.get("content", "") for m in messages
                                           if m.get("role") == "tool" and m.get("tool_call_id") in ids)
                if self.server.debug and not self.server.outputs:
                    print(spec.label, [(m["role"], m.get("tool_call_id"), list(m.keys())) for m in messages[-4:]],
                          ids, flush=True)
            self.server.sent += 1
        else:
            delta = dict(content="[]")
            stop = "stop"
        usage = dict(prompt_tokens=64, completion_tokens=16, total_tokens=80)
        if request.get("stream"):
            choices = [dict(index=0, delta=delta), dict(index=0, delta={}, finish_reason=stop)]
            body = "".join("data: " + json.dumps(dict(choices=[choice])) + "\n\n" for choice in choices)
            body += "data: " + json.dumps(dict(choices=[], usage=usage)) + "\n\ndata: [DONE]\n\n"
        else:
            body = json.dumps(dict(id="recorded", object="chat.completion", usage=usage,
                              choices=[dict(index=0, finish_reason="stop", message=dict(role="assistant", content="[]"))]))
        data = body.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream" if request.get("stream") else "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        try:
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass


def send(peer, message):
    peer.proc.stdin.write(json.dumps(dict(jsonrpc="2.0", **message)).encode() + b"\n")
    peer.proc.stdin.flush()


def authorize(spec, tool, decisions):
    data = tool.get("rawInput") or {}
    exact = data == spec.args or (spec.tool == "write" and data == spec.args | dict(variant="Write"))
    if (spec.decline or len(decisions) >= spec.approvals or not exact
            or tool.get("title", "").lower() != spec.tool):
        return "reject-once"
    return "allow-once"


def execute(peer, server, spec, debug, *, sid=None, meta=None):
    # The same synthetic names are used for both arms. No case can inherit
    # another case's file effects or ACP grants.
    directory = peer.workspace / "sample"
    if directory.exists():
        shutil.rmtree(directory)
    directory.mkdir()
    for name, text in spec.files.items():
        path = directory / name
        path.parent.mkdir(exist_ok=True, parents=True)
        path.write_bytes(text.encode())
    if sid is None:
        session = peer.rpc("session/new", dict(cwd=str(peer.workspace), mcpServers=[], _meta=dict(permissionPosture="default")))["result"]
        sid = session["sessionId"]
    peer.request += 1
    server.active, server.sent, server.outputs, server.available = spec, 0, [], False
    start = time.monotonic_ns()
    params = dict(sessionId=sid, prompt=[dict(type="text", text="Perform the specified file operation, then confirm. " + spec.label)])
    if meta is not None:
        params["_meta"] = meta
    send(peer, dict(method="session/prompt", id=peer.request, params=params))
    decisions, starts, ends, summaries = [], {}, {}, []
    errors = []
    while True:
        message = peer.messages.get(timeout=30)
        if message is None:
            raise EOFError(spec.label)
        if message.get("method") == "session/request_permission":
            tool = message["params"]["toolCall"]
            answer = authorize(spec, tool, decisions)
            decisions.append(answer)
            send(peer, dict(id=message["id"], result={"outcome": dict(outcome="selected", optionId=answer)}))
            continue
        if message.get("method") == "session/update":
            params = message["params"]
            event = params["update"]
            kind, key = event.get("sessionUpdate"), event.get("toolCallId")
            if kind == "tool_call":
                if key in starts or params["sessionId"] != sid:
                    errors.append("unexpected_start")
                starts[key] = event["title"]
            elif kind == "tool_call_update" and event.get("status") in ("completed", "failed"):
                if key in ends or key not in starts or params["sessionId"] != sid:
                    errors.append("unpaired_end")
                ends[key] = event["status"]
                summaries.extend(c["content"]["text"] for c in event.get("content", [])
                                 if c.get("type") == "content" and c.get("content", {}).get("type") == "text")
            continue
        if "method" in message and "id" in message:
            raise ValueError(("Unexpected client method", message["method"]))
        if message.get("id") == peer.request:
            if message.get("result", {}).get("stopReason") != "end_turn":
                errors.append("turn_did_not_end")
            break
    elapsed = (time.monotonic_ns() - start) / 1000000
    if not server.available:
        errors.append("missing_schema")
    if starts.keys() != ends.keys() or len(starts) != 1:
        errors.append("event_count")
    if list(ends.values()) != (["completed"] if spec.success and not spec.decline else ["failed"]):
        errors.append("wrong_status")
    if decisions != (["reject-once"] if spec.decline else ["allow-once"] * spec.approvals):
        errors.append("permission_count_or_args")
    expected = spec.files | spec.after
    paths = {file.relative_to(directory).as_posix(): file.read_bytes() for file in directory.rglob("*") if file.is_file()}
    if paths != {name: text.encode() for name, text in expected.items()}:
        errors.append("unexpected_disk_state")
    output = "\n".join(str(x) for x in server.outputs)
    if spec.success and not spec.decline and not output:
        errors.append("missing_observation")
    if any(x not in output for x in spec.required):
        errors.append("missing_required_data")
    if any(x in output for x in spec.excluded):
        errors.append("unexpected_data")
    row = dict(case=spec.label, tool=spec.tool, status=list(ends.values()), permission=decisions,
               errors=errors, ok=not errors, ms=round(elapsed, 4), response_bytes=len(output.encode()),
               disk_sha256=hashlib.sha256(json.dumps(sorted((name, data.hex()) for name, data in paths.items())).encode()).hexdigest())
    if debug:
        row.update(observation=output.replace(str(peer.workspace), "<work>")[:4096],
                   card="\n".join(summaries).replace(str(peer.workspace), "<work>")[:4096])
    return row


def run_group(binary, server, cases, arm, debug):
    with tempfile.TemporaryDirectory(prefix="aster-tool-replay-") as tmp:
        root = Path(tmp).resolve()
        overlay = root / "replay.acl"
        overlay.write_text('providers "unused" { api_key="synthetic" base_url="http://127.0.0.1:%d/v1" '
                           'models "disabled" {} }\nmemory {llm_extraction=false}\n' % server.server_port)
        with Peer(binary, root, flags=["--config-overlay", overlay]) as peer:
            for spec in cases:
                yield dict(arm=arm, **execute(peer, server, spec, debug))


def scenarios(index):
    # Each seed changes inputs, content, offsets, counts and paths. These
    # are regression examples, not independent samples for a quality CI.
    key = f"{index:03d}"
    file = f"枝-{key}.txt"
    path = f"sample/{file}"
    ending = "\n" if index % 2 == 0 else "\r\n"
    start = 1 + index % 5
    limit = 1 + index % 3
    lines = [f"行{j:02d}-{key}-az" for j in range(12)]
    content = ending.join(lines) + (ending if index % 3 else "")
    selected = lines[start:start+limit]
    rest = lines[:start] + lines[start+limit:]
    yield Spec("range_" + key, "read", dict(file_path=path, offset=start, limit=limit), {file: content},
               required=tuple(selected), excluded=tuple(rest))
    yield Spec("byte_" + key, "read", dict(file_path=path, offset=start, limit=1, byte_offset=3), {file: content},
               required=(lines[start][1:],), excluded=(lines[start], *rest))
    yield Spec("badbyte_" + key, "read", dict(file_path=path, offset=start, limit=1, byte_offset=1+index%2),
               {file: content}, success=False)
    second = "names/list.md"
    yield Spec("many_" + key, "read", dict(files=[dict(path=path, offset=start, limit=1),
               dict(path="sample/"+second)]), {file: content, second: "marker-"+key},
               required=(lines[start], "marker-"+key), excluded=tuple(rest))
    paths = {"pack"+key+"/child": "deep", **{f"note-{i:02d}-{key}.txt": "row" for i in range(8)}}
    names = list(paths)[1:]
    yield Spec("list_" + key, "ls", dict(path="sample", limit=limit, cursor=str(start)), paths,
               required=(*names[start-1:start-1+limit], f"cursor={start+limit}", f"{limit} of 9 entries"),
               excluded=("child", "pack"+key, *names[:start-1], *names[start+limit-1:]))
    yield Spec("expired_" + key, "ls", dict(path="sample", cursor=str(10+index)), paths, success=False)
    docs = {name: f"lead-{i}-{key}\nHit-{i}-{key}\ntail-{i}-{key}\n" for i, name in enumerate(names)}
    match_args = dict(path="sample", query="hit-", mode="grep", case_sensitive=False, cursor=str(start), limit=limit)
    yield Spec("glob_" + key, "search", dict(path="sample", mode="glob", query="*.txt", sort="path",
               cursor=str(start), limit=limit), paths, required=tuple(names[start:start+limit]),
               excluded=tuple(names[:start]+names[start+limit:]))
    match_args["limit"] = min(limit, len(names)-start)
    yield Spec("context_" + key, "search", match_args | dict(context=1), docs,
               required=(f"lead-{start}-{key}", f"Hit-{start}-{key}", f"tail-{start}-{key}"),
               excluded=(f"Hit-{start-1}-{key}",))
    for mode in ["count", "files_with_matches"]:
        yield Spec(mode+"_"+key, "search", match_args | dict(output_mode=mode), docs,
                   required=tuple(names[start:start+limit]), excluded=tuple(names[:start]+names[start+limit:]))
    yield Spec("summary_" + key, "search", dict(path="sample", mode="grep", query="Hit-", output_mode="summary"),
               docs, required=("8 matching line(s) in 8 file(s)",), excluded=tuple(names))
    yield Spec("invalid_" + key, "search", dict(path="sample", mode="grep", query="["+key), docs, success=False)
    write_path = "new-" + file
    yield Spec("write_" + key, "write", dict(file_path="sample/"+write_path, content=content),
               after={write_path: content}, approvals=1)
    yield Spec("decline_" + key, "write", dict(file_path=path, content=content), decline=True, approvals=1)
    addition = f"+{key}-中\n"
    append = dict(file_path="sample/append-"+file, content=addition, mode="append", expected_offset=len(content.encode()))
    yield Spec("append_" + key, "write", append, {"append-"+file: content},
               {"append-"+file: content+addition.replace("\n", ending)}, approvals=1)
    yield Spec("stale_" + key, "write", append | dict(file_path="sample/stale-"+file, expected_offset=index+1), {"stale-"+file: content},
               success=False, approvals=1)
    change = dict(file_path=path, old_string=lines[start], new_string="changed-"+key, expected_replacements=1)
    edited = content.replace(change["old_string"], change["new_string"])
    yield Spec("edit_" + key, "edit", change, {file: content}, {file: edited}, approvals=1)
    yield Spec("preview_" + key, "edit", change | dict(dry_run=True), {file: content}, approvals=1)
    yield Spec("conflict_" + key, "edit", change | dict(file_path="sample/conflict-"+file, old_string="absent"), {"conflict-"+file: content},
               success=False, approvals=1)
    diff = f"@@ -{start+1} +{start+1} @@\n-{lines[start]}\n+changed-{key}\n"
    yield Spec("patch_" + key, "patch", dict(file_path="sample/patch-"+file, diff=diff),
               {"patch-"+file: content}, {"patch-"+file: edited}, approvals=1)


def compare(arms, specs, out, debug=False, group_size=20):
    out.mkdir(parents=True)
    labels = [s.label for s in specs]
    if len(labels) != len(set(labels)) or not labels:
        raise ValueError("Empty or repeated corpus")
    binaries = {arm: sha(binary) for arm, binary in arms.items()}
    corpus = hashlib.sha256(json.dumps([vars(s) for s in specs], sort_keys=True).encode()).hexdigest()
    rows = []
    with ThreadingHTTPServer(("127.0.0.1", 0), Playback) as httpd, (out / "trials.jsonl").open("w") as log:
        httpd.debug = debug
        threading.Thread(target=httpd.serve_forever, daemon=True).start()
        try:
            for group, i in enumerate(range(0, len(specs), group_size)):
                batch = specs[i:i+group_size]
                for arm in sorted(arms, reverse=bool(group % 2)):
                    for row in run_group(arms[arm], httpd, batch, arm, debug):
                        rows.append(row)
                        print(json.dumps(row, ensure_ascii=False), file=log, flush=True)
                        if not row["ok"] and (len(rows) < 100 or debug):
                            print(arm, row["case"], row["errors"], flush=True)
                print("groups", group+1, "trials", len(rows), "passed", sum(r["ok"] for r in rows), flush=True)
        finally:
            httpd.shutdown()
    report = dict(schema="aster.k.tool-replay.v1", corpus_sha256=corpus, source_sha256=sha(Path(__file__)),
                  n=len(specs), live_model=False, trial_sha256=sha(out / "trials.jsonl"), binaries=binaries, arms={})
    for arm in arms:
        data = [r for r in rows if r["arm"] == arm]
        if [r["case"] for r in data] != labels or sha(arms[arm]) != binaries[arm]:
            raise ValueError("Invalid tool evidence")
        report["arms"][arm] = dict(passed=sum(r["ok"] for r in data), n=len(data),
                                   failures=Counter(e for r in data for e in r["errors"]),
                                   tools=Counter(r["tool"] for r in data),
                                   elapsed_ms=distribution(r["ms"] for r in data))
    if set(arms) == {"A", "B"}:
        values = {arm: {r["case"]:r for r in rows if r["arm"] == arm} for arm in arms}
        report["differences"] = {k:[label for label in labels if values["A"][label][k] != values["B"][label][k]]
                                 for k in ("disk_sha256", "status", "permission")}
    dump(out / "report.json", report)
    return all(r["ok"] for r in rows)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--arm", action="append", nargs=2, metavar=("NAME", "BINARY"), required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--seeds", type=int, default=50)
    parser.add_argument("--group", type=int, default=20)
    parser.add_argument("--debug", action="store_true")
    args = parser.parse_args()
    selected = {name:Path(binary).resolve(strict=True) for name,binary in args.arm}
    corpus = [s for index in range(args.seeds) for s in scenarios(index)]
    raise SystemExit(0 if compare(selected, corpus, args.out, args.debug, args.group) else 1)
