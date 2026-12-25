"""Host-authorized legacy imports and step waits across two ACP restarts."""
import argparse
import json
from pathlib import Path
import tempfile
import time

from candidate import dump
from goal_contracts import CONTROL, DEFINITION, STATE, PLAN, create, expect, ok, proposal, reference
from history_contracts import facts_path
from session_contracts import Peer
from toolchain import sha

PREVIEW = "_aster/goal/import/preview"
IMPORT = "_aster/goal/import"
WAIT = "_aster/goal/wait"
GOAL = "检查区域标签"


def wait(view, operation, *, condition=None, evidence=None, step="find"):
    return dict(reference(view, "declare_wait" if condition else "observe_wait", operation),
                step_id=step, condition=condition, evidence=evidence)


def observation(digest, subject="report"):
    return dict(kind="source_revision", observation=dict(
        schema="aster.code.external-observation.v1", kind="external", subject=subject,
        digest=digest, payload="data", source_revision=None, required_action="none"))


def run(writer, reader, root, events):
    def check(name, function):
        entry = dict(test=name, ok=False)
        events.append(entry)
        start = time.monotonic_ns()
        try:
            value = function()
            entry["ok"] = True
            return value
        except Exception as exc:
            entry["failure"] = str(exc)[:200]
            raise
        finally:
            entry["elapsed_ns"] = time.monotonic_ns() - start

    def state():
        return ok(peer, STATE, dict(session_id=sid))

    def reject(method, body):
        before = journal.read_bytes()
        msg = peer.rpc(method, body)
        expect("error" in msg and before == journal.read_bytes(), "invalid command accepted or wrote data")

    def replay(method, body, answer):
        before = journal.read_bytes()
        expect(ok(peer, method, body) == answer and before == journal.read_bytes(), "replay mismatch")

    def settle(view, command, record=True):
        before = journal.read_bytes()
        result = ok(peer, WAIT, command)
        expect(set(result) == {"recorded", "definition"} and result["recorded"] is record, "wait result")
        expect((journal.read_bytes() != before) is record, "wrong wait persistence")
        after = result["definition"]
        if record:
            expect(after["goal_sequence"] > view["goal_sequence"], "wait sequence did not advance")
            replay(WAIT, command, result)
        else:
            expect(after == view, "quiet observation changed projection")
        expect(state()["definition"] == after, "wait state not projected")
        return after

    with Peer(writer, root) as peer:
        sid = ok(peer, "session/new", dict(cwd=str(peer.workspace), mcpServers=[]))["sessionId"]
        journal = facts_path(peer.workspace, sid)
        path = peer.workspace / ".aster/durable-goal.json"
        params = dict(session_id=sid, expected_source=None)
        check("absent", lambda: reject(PREVIEW, params))
        for name, raw in [("ambiguous", '{"objective":"review","paused":true,"unknown":1}'),
                          ("duplicate", '{"objective":"a","objective":"b","paused":false}'),
                          ("no_paused", '{"objective":"review"}'), ("oversize", " " * 65537),
                          ("empty", '{"objective":"  ","paused":false}')]:
            path.write_text(raw)
            check(name, lambda: reject(PREVIEW, params))
        path.unlink()
        if hasattr(Path, "symlink_to"):
            target = root / "outside"
            target.write_text('{"objective":"outside","paused":true}')
            try:
                path.symlink_to(target)
            except OSError:
                events.append(dict(test="symlink", ok=False, failure="symlink unavailable"))
            else:
                check("symlink", lambda: reject(PREVIEW, params))
                path.unlink()
        raw = json.dumps(dict(objective=GOAL, paused=True), ensure_ascii=False) + "\n"
        path.write_text(raw)
        info = check("preview", lambda: ok(peer, PREVIEW, params))
        expect(info["goal"] == dict(objective=GOAL, paused=True), "incorrect preview")
        expected = dict(params, expected_source=info["source"])
        check("preview_compare", lambda: replay(PREVIEW, expected, info))
        command = create(peer.workspace, sid, state()["work_policy_digest"])
        command["import_source"] = dict(identity=info["source"], paused=True)
        check("definition_cannot_import", lambda: reject(DEFINITION, command))
        wrong = dict(command, goal=dict(command["goal"], description="unrelated"))
        check("objective_conflict", lambda: reject(IMPORT, wrong))
        check("pause_mismatch", lambda: reject(IMPORT, dict(command, import_source=dict(command["import_source"], paused=False))))
        path.write_text(raw + " ")
        check("preview_changed", lambda: reject(PREVIEW, expected))
        check("commit_changed", lambda: reject(IMPORT, command))
        path.write_text(raw)
        view = check("commit", lambda: ok(peer, IMPORT, command))
        expect(view["state"] == "paused" and view["import_source"] == command["import_source"], "import posture")
        check("bound_conflict", lambda: reject(PREVIEW, params))
        path.unlink()
        check("commit_replay_source_retired", lambda: replay(IMPORT, command, view))
        load = dict(sessionId=sid, cwd=str(peer.workspace), mcpServers=[])
        saved = state()
    with Peer(reader, root) as peer:
        check("other_load", lambda: ok(peer, "session/load", load))
        check("other_read", lambda: expect(state() == saved, "import lost"))
        view = check("resume", lambda: ok(peer, CONTROL, reference(view, "resume", "resume")))
        proposed = check("propose", lambda: ok(peer, PLAN, proposal(view)))
        check("unaccepted", lambda: reject(WAIT, wait(proposed, "before", condition=dict(kind="utc_due", due_unix_ms=1))))
        view = check("accept", lambda: ok(peer, PLAN, dict(reference(proposed, "accept_plan", "accept"), plan=None,
                                                          proposal_sequence=proposed["plan_fact_sequence"])))
        question = dict(kind="question_answer", question="Which label?")
        check("missing_step", lambda: reject(WAIT, wait(view, "bad", condition=question, step="unknown")))
        check("invalid_due", lambda: reject(WAIT, wait(view, "bad", condition=dict(kind="utc_due", due_unix_ms=0))))
        view = check("question", lambda: settle(view, wait(view, "ask", condition=question)))
        check("wait_tick", lambda: expect(state()["tick"] == "needs_input", "question did not request input"))
        check("overlap", lambda: reject(WAIT, wait(view, "overlap", condition=question)))
        check("evidence_type", lambda: reject(WAIT, wait(view, "wrong", evidence=dict(kind="confirmation_answer", approved=True))))
        check("empty_answer", lambda: reject(WAIT, wait(view, "empty", evidence=dict(kind="question_answer", answer=" "))))
        saved = state()
    with Peer(writer, root) as peer:
        check("return_load", lambda: ok(peer, "session/load", load))
        check("return_read", lambda: expect(state() == saved, "wait lost"))
        view = check("answer", lambda: settle(view, wait(view, "answer", evidence=dict(kind="question_answer", answer="blue"))))
        check("advance_tick", lambda: expect(state()["tick"] == "advance", "observation did not unblock"))
        check("extra_observation", lambda: reject(WAIT, wait(view, "again", evidence=dict(kind="question_answer", answer="x"))))
        view = check("confirmation", lambda: settle(view, wait(view, "confirm", condition=dict(kind="confirmation_answer", request="Proceed?"))))
        view = check("declined", lambda: settle(view, wait(view, "decline", evidence=dict(kind="confirmation_answer", approved=False))))
        view = check("watch", lambda: settle(view, wait(view, "watch", condition=dict(kind="source_revision", subject="report", after_digest="v1"))))
        check("source_mismatch", lambda: reject(WAIT, wait(view, "wrong", evidence=observation("v2", "other"))))
        check("unchanged", lambda: settle(view, wait(view, "observe", evidence=observation("v1")), False))
        view = check("changed", lambda: settle(view, wait(view, "observe", evidence=observation("v2"))))
        view = check("past", lambda: settle(view, wait(view, "past", condition=dict(kind="utc_due", due_unix_ms=1))))
        check("forged_time", lambda: reject(WAIT, wait(view, "fake", evidence=dict(kind="utc_due", observed_unix_ms=100))))
        view = check("due", lambda: settle(view, wait(view, "due", evidence=dict(kind="utc_due"))))
        view = check("future", lambda: settle(view, wait(view, "future", condition=dict(kind="utc_due", due_unix_ms=4102444800000))))
        check("quiet_due", lambda: settle(view, wait(view, "later", evidence=dict(kind="utc_due")), False))
        view = check("pause", lambda: ok(peer, CONTROL, reference(view, "pause", "pause")))
        expect(view["import_source"] == command["import_source"] and len(view["waits"]) == 5, "lost waits or source")
        saved = state()
    with Peer(reader, root) as peer:
        check("reload", lambda: ok(peer, "session/load", load))
        check("final_projection", lambda: expect(state() == saved, "wait projection mismatch"))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--arm", nargs=2, action="append", required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    args.out.mkdir(parents=True)
    failed = False
    for left, file in args.arm:
        for right, second in args.arm:
            writer, reader = [Path(p).resolve(strict=True) for p in (file, second)]
            rows = []
            with tempfile.TemporaryDirectory() as tmp:
                try:
                    run(writer, reader, Path(tmp).resolve(), rows)
                except Exception as exc:
                    if not rows or rows[-1]["ok"]:
                        rows.append(dict(test="invariant", ok=False, failure=str(exc)[:200]))
            bad = [row for row in rows if not row["ok"]]
            dump(args.out / f"{left}-{right}.json", dict(writer=sha(writer), reader=sha(reader), suite=sha(Path(__file__)), results=rows))
            print(left, right, len(rows), "failed", len(bad), bad[:1])
            failed |= bool(bad)
    raise SystemExit(int(failed))


if __name__ == "__main__":
    main()
