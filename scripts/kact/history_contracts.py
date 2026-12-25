"""Independent transcript and prefix checks over isolated ACP processes."""
import argparse
import copy
import hashlib
import json
from pathlib import Path
import tempfile
import time

from candidate import dump
from session_contracts import Peer
from toolchain import sha

PAGE = "_aster/session/transcript/page/v1"
SCHEMA = "aster.acp.session-transcript-page.v1"
FORK = "_aster/session/fork/prefix/v1"
FORK_SCHEMA = "aster.acp.session-prefix-fork.v1"


def compact(value):
    return json.dumps(value, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode()


def source_cut(facts):
    state = hashlib.sha256()
    for seq, fact in enumerate(facts, 1):
        assert fact["seq"] == seq, "source_sequence"
        state.update(f"{seq}{fact['type']}{fact['key']}{fact.get('cause') or ''}".encode())
        state.update(compact(fact["payload"]))
        state.update(b"\xff")
    return dict(seq=len(facts), digest=state.hexdigest())


def digest(rows):
    return "sha256:" + hashlib.sha256(b"aster.code.session-transcript-entry.v1\0" + compact(rows)).hexdigest()


def page_request(work, sid, **options):
    return dict(schema=SCHEMA, sessionId=sid, cwd=str(work), operationId="inspect-history", **options)


def fork_request(work, sid, child, entry, cut):
    return dict(schema=FORK_SCHEMA, sessionId=sid, operationId="fork-history",
                request=dict(boundary_entry_id=entry, expected_cut=cut, target_session_id=child,
                             expected_workspace=str(work)))


def facts_path(work, sid):
    paths = list((work / ".aster/sessions").glob(f"*/{sid}/{sid}.jsonl"))
    legacy = work / ".aster/effect-log" / f"{sid}.jsonl"
    if legacy.is_file():
        paths.append(legacy)
    assert len(paths) == 1 and not paths[0].is_symlink(), "fact_log_location"
    path, = paths
    return path


def verify_page(result, sid, facts, limit, previous=0):
    page = result["page"]
    assert set(result) == {"schema", "operationId", "sessionId", "page"}, "response_shape"
    assert result["schema"] == SCHEMA and result["sessionId"] == sid and page["session_id"] == sid, "session"
    assert result["operationId"] == "inspect-history", "operation"
    assert page["source_cut"] == source_cut(facts), "source_cut"
    assert len(page["entries"]) <= limit, "page_length"
    for row in page["entries"]:
        first, last = (row["source_span"][k] for k in ("first_seq", "last_seq"))
        assert previous < first <= last <= len(facts) and first == row["fact_seq"], "source_span"
        expected = digest(facts[first-1:last])
        assert row["digest"] == expected and row["entry_id"] == f"fact:{first}:{expected}", "entry_id"
        assert row["kind"] == row["payload"]["kind"], "payload_tag"
        previous = last
    if page["next_cursor"]:
        assert len(page["entries"]) == limit, "short_page"
        assert page["next_cursor"] == dict(session_id=sid, after_entry_id=page["entries"][-1]["entry_id"],
                                            source_cut=page["source_cut"]), "next_cursor"
    return previous


def corpus(initial=()):
    facts = list(initial)

    def add(kind, body):
        seq = len(facts) + 1
        facts.append(dict(seq=seq, type=kind, key=f"event-{seq}", cause=None, payload=body))

    add("user.message", dict(text='初始输入 a "b"\n'))
    add("model.turn", dict(kind="text", text="有一棵树 🌲"))
    add("turn.complete", dict(terminal="narrative", effect_digest=None, forced_stop=None, log_cut=source_cut(facts)))
    add("user.message", dict(text="Inspect the file."))
    add("model.turn", dict(kind="tool", call=dict(id="one", name="read", args=dict(file_path="in.txt"),
                                                 needs_confirmation=False, text="Opening in.txt."),
                           also=[dict(id="two", name="ls", args={}, needs_confirmation=False)]))
    add("tool.prepared", dict(identity=dict(tool_call_id="one")))
    add("tool.result", dict(toolCallId="one", ok=True,
                            output=compact(dict(kind="aster.fact_tool_result", text="row", images=[])).decode()))
    add("tool.result", dict(toolCallId="two", ok=False, output="not available"))
    add("model.turn", dict(kind="text", text="done"))
    add("turn.complete", dict(terminal="narrative", effect_digest=None, forced_stop=None, log_cut=source_cut(facts)))
    add("compaction.done", dict(summary="An inspection", kept=["before", "after"]))
    add("user.message", dict(text="picture", images=[dict(id="one")]))
    return facts


def check(binary, root):
    results = []
    with Peer(binary, root) as peer:
        sid = peer.rpc("session/new", dict(cwd=str(peer.workspace), mcpServers=[]))["result"]["sessionId"]
        path = facts_path(peer.workspace, sid)
        # The Rust agent binds the immutable standing context and policy
        # prefix at creation. Keep the supplied prefix on both arms.
        initial = [json.loads(line) for line in path.read_bytes().splitlines()]
        facts = corpus(initial)

        def publish(records):
            path.write_bytes(b"".join(compact(f) + b"\n" for f in records))

        def query(**options):
            return peer.rpc(PAGE, page_request(peer.workspace, sid, **options))

        def run(name, function):
            begin = time.perf_counter_ns()
            row = dict(name=name)
            try:
                function()
                row["ok"] = True
            except Exception as exc:
                row.update(ok=False, reason=type(exc).__name__)
                if type(exc) is AssertionError and str(exc).replace("_", "").isalnum():
                    row["check"] = str(exc)
            row["ms"] = round((time.perf_counter_ns()-begin)/1e6, 3)
            results.append(row)

        def paginate(limit):
            cursor = None
            previous = 0
            entries = []
            while True:
                reply = query(cursor=cursor, limit=limit)
                assert "result" in reply, "valid_page_rejected"
                result = reply["result"]
                previous = verify_page(result, sid, facts, limit, previous)
                entries.extend(result["page"]["entries"])
                cursor = result["page"]["next_cursor"]
                if cursor is None:
                    break
            assert [e["kind"] for e in entries] == ["user","assistant","turn_complete","user","tool","assistant",
                                                      "turn_complete","compaction","legacy_history"], "kind_order"
            assert entries[0]["payload"]["text"] == facts[len(initial)]["payload"]["text"], "utf8"
            tool = entries[4]["payload"]
            assert tool["complete"] and len(tool["calls"]) == 2, "tool_set"
            assert tool["results"] == [dict(tool_call_id="one", ok=True, output="row"),
                                       dict(tool_call_id="two", ok=False, output="not available")], "results"
            assert entries[-2]["payload"]["kept_lines"] == 2, "kept_lines"

        publish(facts)
        for limit in (1, 2, 3, 5, 7, 8, 9, 10, 50, 256):
            run(f"page_{limit}", lambda: paginate(limit))

        def refuse(**params):
            assert query(**params).get("error", {}).get("code") == -32602, "expected_invalid_params"

        for i, limit in enumerate((0, -1, False, 257, 1000, "2", 1.25)):
            run(f"bad_limit_{i}", lambda: refuse(limit=limit))
        base = len(initial)
        cursor = dict(session_id=sid, after_entry_id=f"fact:{base + 1}:" + digest(facts[base:base+1]), source_cut=source_cut(facts))
        for i, change in enumerate((dict(session_id="another"), dict(after_entry_id="101"), dict(source_cut=source_cut(facts[:-1])),
                                    dict(source_cut=dict(seq=len(facts), digest="0"*64)), dict(extra=True))):
            run(f"bad_cursor_{i}", lambda: refuse(cursor=cursor | change))
        for i, (where, what) in enumerate([(0, dict(type="user.unknown")), (0, dict(seq=38)), (4, dict(type="orphan")),
                (5, dict(type="tool.unsupported")), (6, dict(payload=dict(toolCallId="two", ok=True, output="foreign"))),
                (7, dict(payload=dict(toolCallId="two", ok=1))), (10, dict(payload=dict(summary="summary", kept=[1])))]):
            corrupted = copy.deepcopy(facts)
            corrupted[base + where].update(what)
            publish(corrupted)
            run(f"corrupt_{i}", refuse)
        publish(facts[:-1])
        run("stale_cursor", lambda: refuse(cursor=cursor))
    return results


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--arm", nargs=2, action="append", required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    args.out.mkdir(parents=True)
    failures = 0
    for arm, path in args.arm:
        binary = Path(path).resolve(strict=True)
        with tempfile.TemporaryDirectory() as root:
            rows = check(binary, Path(root).resolve())
        bad = [r for r in rows if not r["ok"]]
        dump(args.out / f"{arm}.json", dict(arm=arm, binary=sha(binary), suite=sha(Path(__file__)), results=rows))
        print(arm, len(rows), "failed", len(bad), bad[:3])
        failures += len(bad)
    raise SystemExit(int(bool(failures)))


if __name__ == "__main__":
    main()
