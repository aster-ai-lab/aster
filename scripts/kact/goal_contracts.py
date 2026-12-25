"""Exercise goal admission and recovery in both directions with original ACP processes.

The host commands run offline. Both processes open the same disposable session
one after the other. No session, config, or credentials from the operator enter
the fixture. A model turn belongs in live_features, not in this protocol suite.
"""
import argparse
from copy import deepcopy
import json
from pathlib import Path
import tempfile
import time

from candidate import dump
from history_contracts import facts_path
from session_contracts import Peer
from toolchain import sha

STATE = "_aster/goal/state"
DEFINITION = "_aster/goal/definition"
PLAN = "_aster/goal/plan"
CONTROL = "_aster/goal/control"


def reference(view, action, op):
    binding = view["binding"]
    return dict(kind=action, operation_id=op, goal_id=binding["goal_id"],
                session_id=binding["session_id"], workspace=binding["workspace"],
                work_policy_digest=binding["work_policy_digest"],
                expected_goal_revision=binding["goal_revision"],
                expected_plan_revision=view["plan_revision"],
                expected_goal_sequence=view["goal_sequence"])


def create(root, sid, policy):
    return dict(kind="create", operation_id="begin", goal_id="review", session_id=sid,
                workspace=dict(id=str(root), display_root=str(root)), work_policy_digest=policy,
                goal=dict(description="检查区域标签", success_criteria=["Label is blue."],
                          progress=0.0, achieved=False, created_at=1234, achieved_at=None),
                scope_fact_sequences=[], non_goals=["Leave old.txt unchanged."],
                expected_goal_revision=None, expected_plan_revision=None, expected_goal_sequence=None)


def proposal(view):
    request = reference(view, "propose_plan", "propose")
    request["proposal_sequence"] = None
    request["plan"] = dict(
        goal="Check the label", complexity="Simple", estimated_steps=2, required_tools=["read", "ls"],
        steps=[dict(id="find", content="Locate the note", priority="high", status="pending",
                    tool="ls", success_criteria="The path is known."),
               dict(id="check", content="Check the label", priority="medium", status="pending",
                    dependencies=["find"], success_criteria="It is blue.")])
    return request


def ok(peer, method, params):
    result = peer.rpc(method, params)
    if "result" not in result:
        raise ValueError((method, result.get("error", {}).get("code")))
    return result["result"]


def expect(condition, message):
    if not condition:
        raise ValueError(message)


def check(writer, reader, root):
    rows = []
    start = time.perf_counter_ns()

    def record(name, func):
        before = time.perf_counter_ns()
        try:
            value = func()
            row = dict(ok=True)
        except Exception as exc:
            value = None
            row = dict(ok=False, issue=type(exc).__name__, detail=str(exc)[:175])
        rows.append(dict(name=name, elapsed_ns=time.perf_counter_ns() - before, **row))
        return value

    with Peer(writer, root) as peer:
        def reject(method, command):
            before = facts.read_bytes()
            response = peer.rpc(method, command)
            expect("error" in response, "operation succeeded")
            expect(facts.read_bytes() == before, "rejected operation mutated facts")

        def repeat(method, command, original):
            before = facts.read_bytes()
            expect(ok(peer, method, command) == original, "different replay")
            expect(before == facts.read_bytes(), "replay appended an operation")

        def state():
            return ok(peer, STATE, {"session_id": sid})

        sid = ok(peer, "session/new", dict(cwd=str(peer.workspace), mcpServers=[]))["sessionId"]
        facts = facts_path(peer.workspace, sid)
        initial = state()
        command = create(peer.workspace, sid, initial["work_policy_digest"])
        for name, change in (
            ("other_workspace", dict(workspace=dict(id="/else", display_root="/else"))),
            ("wrong_policy", dict(work_policy_digest="sha256:" + "f" * 64)),
            ("false_achievement", dict(goal=dict(command["goal"], achieved=True))),
            ("future_scope", dict(scope_fact_sequences=[9000])),
            ("claim_progress", dict(goal=dict(command["goal"], progress=0.9))),
            ("duplicate_scope", dict(scope_fact_sequences=[1, 1])),
            ("empty_criteria", dict(goal=dict(command["goal"], success_criteria=[]))),
            ("invalid_creation_revision", dict(expected_plan_revision=1)),
        ):
            record(name, lambda: reject(DEFINITION, {**command, **change}))
        created = record("create", lambda: ok(peer, DEFINITION, command))
        if not created:
            return rows
        record("create_idempotent", lambda: repeat(DEFINITION, command, created))
        record("conflicting_operation", lambda: reject(DEFINITION, dict(command, non_goals=[])))
        propose = proposal(created)
        for name in ("duplicate_id", "unknown_dependency", "cycle", "self_dependency",
                     "duplicate_dependency", "unknown_field", "missing_step_criterion"):
            bad = deepcopy(propose)
            first, second = bad["plan"]["steps"]
            if name == "duplicate_id":
                second["id"] = first["id"]
            elif name == "unknown_dependency":
                second["dependencies"] = ["absent"]
            elif name == "cycle":
                first["dependencies"] = [second["id"]]
            elif name == "self_dependency":
                first["dependencies"] = [first["id"]]
            elif name == "duplicate_dependency":
                second["dependencies"].append(first["id"])
            elif name == "unknown_field":
                second["bogus"] = True
            else:
                del first["success_criteria"]
            record(name, lambda: reject(PLAN, bad))
        proposed = record("propose", lambda: ok(peer, PLAN, propose))
        if not proposed:
            return rows
        record("proposal_idempotent", lambda: repeat(PLAN, propose, proposed))
        accept = dict(reference(proposed, "accept_plan", "accept"), plan=None,
                      proposal_sequence=proposed["plan_fact_sequence"])
        record("wrong_proposal", lambda: reject(PLAN, dict(accept, proposal_sequence=1)))
        accepted = record("accept", lambda: ok(peer, PLAN, accept))
        if not accepted:
            return rows
        record("stale_pause", lambda: reject(CONTROL, reference(proposed, "pause", "pause")))
        paused = record("pause", lambda: ok(peer, CONTROL, reference(accepted, "pause", "pause")))
        if not paused:
            return rows
        record("prior_operation_idempotent", lambda: repeat(PLAN, propose, proposed))
        record("state_projection", lambda: expect(state()["definition"] == paused, "projection differs"))
        bound = state()

    with Peer(reader, root) as peer:
        params = dict(sessionId=sid, cwd=str(peer.workspace), mcpServers=[])
        record("cross_load", lambda: ok(peer, "session/load", params))
        record("cross_projection", lambda: expect(state() == bound, "reopened definition differs"))
        resumed = record("cross_resume", lambda: ok(peer, CONTROL, reference(paused, "resume", "resume")))
        if not resumed:
            return rows
        record("cross_cancel", lambda: ok(peer, CONTROL, reference(resumed, "cancel", "cancel")))
        closed = state()
        record("terminal_state", lambda: expect(closed["definition"]["state"] == "cancelled", "nonterminal"))
        record("terminal_reject", lambda: reject(CONTROL, reference(closed["definition"], "pause", "invalid")))
    with Peer(writer, root) as peer:
        record("roundtrip_load", lambda: ok(peer, "session/load", params))
        record("roundtrip_projection", lambda: expect(state() == closed, "roundtrip differs"))
    expect(time.perf_counter_ns() >= start, "clock regression")
    return rows


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--arm", nargs=2, action="append", required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    args.out.mkdir(parents=True)
    failures = 0
    for name, path in args.arm:
        for other, target in args.arm:
            writer, reader = [Path(item).resolve(strict=True) for item in (path, target)]
            with tempfile.TemporaryDirectory() as folder:
                rows = check(writer, reader, Path(folder).resolve())
            bad = [r for r in rows if not r["ok"]]
            report = dict(writer=sha(writer), reader=sha(reader), suite=sha(Path(__file__)), results=rows)
            dump(args.out / f"{name}-{other}.json", report)
            print(name, other, len(rows), "failed", len(bad), [r["name"] for r in bad])
            failures += len(bad)
    raise SystemExit(int(bool(failures)))


if __name__ == "__main__":
    main()
