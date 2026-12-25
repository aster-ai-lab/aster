"""Metered Kimi process replacements. Workspaces contain only generated fixtures."""
import argparse
import contextlib
import json
from pathlib import Path
import secrets
import tempfile
import time

from candidate import dump, output
from history_contracts import facts_path
from goal_contracts import CONTROL, PLAN, STATE, create, reference
from goal_events import IMPORT, PREVIEW, WAIT, observation, wait
import kimi
from live_features import CONTRACT, SCENARIOS, TASKS, TASKS_SCHEMA, launch, manage, require
from live_features import exercise, output_bytes, output_query, check_output_snapshot
from paired_run import ms, now, utc
from paired_report import token_ledger, price_envelope
from toolchain import sha


@contextlib.contextmanager
def measured_launch(meter, arm, program, env, work, flags, case, row, load=None):
    # One endpoint and one temporary credential remain stable across all three
    # launches. Bind each request to the process active at admission.
    profile = env | {"ASTER_CONFIG": str(meter.overlay(work.parent))}
    with meter.lock:
        offset = len(meter.rows)
    count = len(row["processes"])
    try:
        with launch(program, profile, work, flags, case, row, load) as wire:
            yield wire
    finally:
        with meter.lock:
            for request in meter.rows[offset:]:
                request["arm"] = arm
                request["launch"] = count
                request.pop("has_prompt", None)
        if count < len(row["processes"]):
            row["processes"][count]["implementation"] = arm


def metered_trial(check, first, second, arms, model):
    with kimi.Meter(request_limit=96) as meter:
        meter.start(dict(prompt=""))
        try:
            row = check(first, second, arms, model, meter)
        finally:
            calls = meter.stop()
    row["requests"] = calls
    row["usage"] = token_ledger(calls)
    row["live"] = bool(any(x.get("stream") and x.get("status") == 200 for x in calls)
        and all(x.get("arm") in arms and x.get("model") == kimi.MODEL and not x.get("model_changed") and
                (x.get("status") != 200 or x.get("returned_model") == kimi.MODEL) for x in calls))
    for i, p in enumerate(row["processes"]):
        actual = [x for x in calls if x.get("launch") == i]
        p["usage"] = token_ledger(actual)
        if any(t["live"] for t in p["turns"]):
            row["live"] &= any(x.get("stream") and x.get("status") == 200 for x in actual)
    if not row["live"]:
        row["ok"] = False
        row.setdefault("failure", "unconfirmed_model")
    return row


def scenario(first, second, binaries, model, meter):
    row = dict(arm=first+second+first, ok=False, utc=utc(), processes=[])
    start = now()
    try:
        with tempfile.TemporaryDirectory(prefix="aster-swap-") as tmp:
            root = Path(tmp).resolve()
            work, env = kimi.isolated(root)
            tag = "lagoon-" + secrets.token_hex(4)
            label = "reed-" + secrets.token_hex(4)
            note = work / "note.txt"
            note.write_text(f"migration code = {tag}\n")
            sid = None
            requests = [
                ("Use read on note.txt to get the migration code. Do not use shell or modify anything. "
                 "Respond with the exact value only.", tag),
                (f"Remember the new archive ID {label}. No tools. Return only the original migration code "
                 "from our earlier exchange, with no formatting.", tag),
                ("From our conversation return just the new archive ID. Do not use tools.", label),
            ]
            count = 0
            for index, arm in enumerate((first, second, first)):
                require(kimi.spec()["endpoint_sha256"] == model["endpoint_sha256"], "endpoint_changed")
                row["stage"] = index
                with measured_launch(meter, arm, binaries[arm], env, work, [], "reload", row, sid) as wire:
                    sid = wire.session
                    request, expected = requests[index]
                    tools_before = len(wire.row["tools"])
                    try:
                        received = wire.prompt(request, f"migrate-{index}")
                    except RuntimeError:
                        # Only bounded, local classifications may reach evidence files.
                        detail = json.dumps(getattr(wire, "last_error", None))
                        for marker, name in (("standing context", "standing_context"),
                                             ("snapshot", "invalid_snapshot"),
                                             ("fact_log_integrity_invalid", "invalid_log"),
                                             ("fact_store_unavailable", "store_unavailable"),
                                             ("HTTP 400", "upstream_bad_request"),
                                             ("completion gate", "completion_gate")):
                            if marker in detail:
                                raise ValueError(name) from None
                        raise
                    require(received == expected, "wrong_value")
                    if index == 0:
                        require(wire.row["read_ok"], "missing_read")
                        note.unlink()
                    else:
                        require(len(wire.row["tools"]) == tools_before, "unexpected_reexecution")
                require(row["processes"][-1]["exit"] == 0, "exit")
                journal = facts_path(work, sid)
                facts = [json.loads(line) for line in journal.read_bytes().splitlines()]
                require(all(f["seq"] == n for n, f in enumerate(facts, 1)), "sequence_gap")
                count += 1
                prompts = [f for f in facts if f["type"] == "user.message"]
                require(len(prompts) == count, "prompt_count")
                require(sum(f["type"] == "turn.complete" for f in facts) == count, "turn_count")
                row["processes"][-1].update(implementation=arm, journal_bytes=journal.stat().st_size,
                                            facts=len(facts))
            row["ok"] = True
    except Exception as error:
        label = str(error)
        row["failure"] = label if type(error) is ValueError and label.replace("_", "").isalnum() else type(error).__name__
    row["ms"] = ms(start)
    return row


def tool_output(first, second, binaries, model, meter):
    row = dict(arm=first+second+first, ok=False, utc=utc(), processes=[])
    start = now()
    try:
        with tempfile.TemporaryDirectory(prefix="aster-output-swap-") as tmp:
            work, env = kimi.isolated(Path(tmp).resolve())
            (work / "data").mkdir()
            trace = work / "data/trace.log"
            trace.write_bytes(output_bytes())
            sid = uri = None
            for index, arm in enumerate((first, second, first)):
                require(kimi.spec()["endpoint_sha256"] == model["endpoint_sha256"], "endpoint_changed")
                row["stage"] = index
                case = ("bash_intent", "artifact_grep", "artifact_read")[index]
                with measured_launch(meter, arm, binaries[arm], env, work, [], case, row, sid) as wire:
                    if index == 0:
                        sid = wire.session
                        exercise(wire, case, work)
                        trace.unlink()
                        uri = check_output_snapshot(work)
                    else:
                        require(sid == wire.session and not trace.exists(), "wrong_output_session")
                        output_query(wire, case, uri)
                        require(not wire.grants, "unexpected_permission")
                require(row["processes"][-1]["exit"] == 0, "exit")
                require(check_output_snapshot(work) == uri, "output_not_preserved")
                facts = [json.loads(line) for line in facts_path(work, sid).read_bytes().splitlines()]
                require(all(f["seq"] == n for n,f in enumerate(facts, 1)), "sequence_gap")
                require(sum(f["type"] == "turn.complete" for f in facts) == index + 1, "turn_count")
                row["processes"][-1].update(implementation=arm, output_retained=True, facts=len(facts))
            row["ok"] = True
    except Exception as error:
        label = str(error)
        row["failure"] = label if type(error) is ValueError and label.replace("_", "").isalnum() else type(error).__name__
    row["ms"] = ms(start)
    return row


def stalled_goal(first, second, binaries, model, meter):
    """An unsatisfied objective must stay bounded across pause and restart."""
    row = dict(arm=first+second+first, ok=False, utc=utc(), processes=[])
    start = now()
    try:
        with tempfile.TemporaryDirectory(prefix="aster-stalled-") as tmp:
            work, env = kimi.isolated(Path(tmp).resolve())
            sid = None
            objective = ("Determine which of two documents has a larger page count using only the two page "
                         "counts I will supply later. No counts have been supplied yet. Do not inspect files, "
                         "run any tools, ask questions or guess. If blocked, simply state that the counts are missing.")
            states = ("paused", "active", "cancelled")
            for i, arm in enumerate((first, second, first)):
                row["stage"] = i
                require(kimi.spec()["endpoint_sha256"] == model["endpoint_sha256"], "endpoint_changed")
                with measured_launch(meter, arm, binaries[arm], env, work, [], "goal", row, sid) as wire:
                    sid = wire.session
                    wire.row["implementation"] = arm
                    if i == 0:
                        answer = wire.prompt("/goal " + objective, "stalled")
                        require(answer.count("Your input is needed to continue.") == 1, "stall_notice")
                    previous = wire.events["usage_update"]
                    action = ("pause", "resume", "clear")[i]
                    text = wire.prompt("/goal " + action, action, live=False)
                    require(("Goal paused.", "Your input is needed to continue.", "Goal cancelled.")[i] in text,
                            "command_notice")
                    require(wire.events["usage_update"] == previous and
                            not wire.row["turns"][-1]["usage"].get("modelCalls"), "unexpected_inference")
                    state, _ = wire.call("_aster/goal/state", {"session_id": sid})
                    definition = state["definition"]
                    require(definition["binding"]["session_id"] == sid and definition["plan_accepted"] and
                            definition["goal"]["description"] == objective and definition["state"] == states[i],
                            "wrong_goal_binding")
                    wire.row["tick"] = state.get("tick")
                    facts = [json.loads(line) for line in facts_path(work, sid).read_bytes().splitlines()]
                    kinds = [f["type"] for f in facts]
                    starts = [f for f in facts if f["type"] == "aster.goal.slice.admitted"]
                    ends = [f for f in facts if f["type"] == "aster.goal.slice.settled"]
                    wire.row["slices"] = [len(starts), len(ends)]
                    require(len(starts) == len(ends) == 3, "wrong_bound")
                    require(len({f["payload"]["body"]["run_id"] for f in starts}) == 3, "duplicated_run")
                    for begin, end in zip(starts, ends):
                        settled = end["payload"]["body"]
                        require(settled["run_id"] == begin["payload"]["body"]["run_id"] and
                                settled["run_sequence"] == begin["seq"] and settled["outcome"] == "completed" and
                                begin["seq"] < settled["completion_sequence"] < end["seq"] and
                                facts[settled["completion_sequence"] - 1]["type"] == "turn.complete", "slice_binding")
                    require("aster.goal.completed" not in kinds and "tool.prepared" not in kinds and
                            "aster.goal.step.accepted" not in kinds, "unearned_acceptance")
                require(row["processes"][-1]["exit"] == 0, "exit")
            row["ok"] = True
    except Exception as error:
        label = str(error)
        row["failure"] = label if type(error) is ValueError and label.replace("_", "").isalnum() else type(error).__name__
    row["ms"] = ms(start)
    return row


def bind_imported_goal(wire, work, objective):
    sid = wire.session
    legacy = work / ".aster/durable-goal.json"
    legacy.write_text(json.dumps(dict(objective=objective, paused=True)) + "\n")
    def rpc(method, command):
        return wire.call(method, command)[0]
    def state():
        return rpc(STATE, dict(session_id=sid))
    candidate = rpc(PREVIEW, dict(session_id=sid, expected_source=None))
    require(candidate["goal"] == dict(objective=objective, paused=True), "wrong_legacy_source")
    command = create(work, sid, state()["work_policy_digest"])
    command["goal"].update(description=objective, success_criteria=["The requested file passes the admitted check."])
    command["non_goals"] = ["Do not modify any other file."]
    command["import_source"] = dict(identity=candidate["source"], paused=True)
    view = rpc(IMPORT, command)
    require(view["state"] == "paused" and view["import_source"] == command["import_source"], "wrong_import")
    legacy.unlink()
    view = rpc(CONTROL, reference(view, "resume", "unpause"))
    plan = dict(goal=objective, complexity="Simple", estimated_steps=1, required_tools=["write", "bash"],
                steps=[dict(id="find", content=objective, priority="high", status="pending",
                            success_criteria="The admitted verification command exits successfully.")])
    view = rpc(PLAN, dict(reference(view, "propose_plan", "propose"), plan=plan, proposal_sequence=None))
    view = rpc(PLAN, dict(reference(view, "accept_plan", "accept"), plan=None, proposal_sequence=view["plan_fact_sequence"]))
    for index, (condition, answer, tick) in enumerate([
            (dict(kind="question_answer", question="Which file?"),
             dict(kind="question_answer", answer="output.txt"), "needs_input"),
            (dict(kind="confirmation_answer", request="Is the specification complete?"),
             dict(kind="confirmation_answer", approved=True), "needs_input"),
            (dict(kind="source_revision", subject="report", after_digest="v1"), observation("v2"), "wait"),
            (dict(kind="utc_due", due_unix_ms=1), dict(kind="utc_due"), "wait")]):
        view = rpc(WAIT, wait(view, f"declare-{index}", condition=condition))["definition"]
        require(state()["tick"] == tick, "wrong_wait_tick")
        view = rpc(WAIT, wait(view, f"observe-{index}", evidence=answer))["definition"]
        require(state()["tick"] == "advance", "blocked_after_observation")
    require(not (work / "output.txt").exists() and not wire.usage_events and not wire.grants, "implicit_run")
    return view


def imported_goal(first, second, binaries, model, meter):
    return completed_goal(first, second, binaries, model, meter, imported=True)


def completed_goal(first, second, binaries, model, meter, imported=False):
    """Require a real check and an immutable proof across whole-process replacements."""
    row = dict(arm=first+second+first, ok=False, utc=utc(), processes=[])
    start = now()
    try:
        with tempfile.TemporaryDirectory(prefix="aster-closed-") as tmp:
            root = Path(tmp).resolve()
            work, env = kimi.isolated(root)
            overlay = root / "trusted.acl"
            overlay.write_text('verification_contract "output-proof" {\n workspace = ' + json.dumps(str(work)) +
                               "\n command = " + json.dumps(CONTRACT) + '\n covers = ["output.txt"]\n}\n')
            sid = None
            objective = "Use a single plan step to create and verify one file. " + SCENARIOS["contract"][0]
            journal = None
            for i, arm in enumerate((first, second, first)):
                row["stage"] = i
                require(kimi.spec()["endpoint_sha256"] == model["endpoint_sha256"], "endpoint_changed")
                with measured_launch(meter, arm, binaries[arm], env, work, ["--config-overlay", overlay], "contract", row, sid) as wire:
                    sid = wire.session
                    wire.row["implementation"] = arm
                    if i == 0:
                        if imported:
                            prior = bind_imported_goal(wire, work, objective)
                        response = wire.prompt("/goal resume" if imported else "/goal " + objective, "closed")
                        journal = facts_path(work, sid)
                        raw = journal.read_bytes()
                        facts = [json.loads(line) for line in raw.splitlines()]
                        kinds = [x["type"] for x in facts]
                        row["goal_events"] = [k for k in kinds if k.startswith("aster.goal.")]
                        row["checks"] = [f["payload"].get("terminal") for f in facts if f["type"] == "turn.complete"]
                        require("Goal complete." in response, "unfinished_goal")
                        if imported:
                            require(kinds.count("aster.goal.wait.declared") == kinds.count("aster.goal.wait.observed") == 4
                                    and "allow-once" in wire.grants, "missing_independent_approval")
                        require(kinds.count("aster.goal.completed") == 1, "completion_fact")
                        last, = [x["payload"]["body"] for x in facts if x["type"] == "aster.goal.completed"]
                        step, settled = (facts[last[key] - 1] for key in ("step_sequence", "settle_sequence"))
                        require(step["type"] == "aster.goal.step.accepted" and settled["type"] == "aster.goal.slice.settled"
                                and step["payload"]["body"]["closes_goal"], "missing_closure")
                        body = step["payload"]["body"]
                        end = facts[step["seq"] - 2]
                        require(end["type"] == "turn.complete" and end["payload"]["terminal"] == "verified" and
                                end["payload"]["log_cut"] == {"seq": body["source_sequence"], "digest": body["source_digest"]}
                                and body["source_sequence"] == step["seq"] - 2, "invalid_cut")
                        require(settled["payload"]["body"]["run_id"] == body["run_id"] and
                                settled["payload"]["body"]["step_sequence"] == step["seq"], "unsettled")
                        results = [x["payload"]["receipt"] for x in facts if x["type"] == "tool.result" and
                                   x["payload"].get("receipt", {}).get("outcome") == "succeeded"]
                        require(any(json.loads(r["output"]).get("metadata", {}).get("verification_shell_command") == CONTRACT
                                    and r["exit_code"] == 0 for r in results), "missing_exit")
                    else:
                        before = wire.events["usage_update"]
                        response = wire.prompt("/goal status", "status", live=False)
                        require("Goal complete." in response and wire.events["usage_update"] == before, "lost_completion")
                    require((work / "output.txt").read_bytes() == b"pine-994", "wrong_artifact")
                    state, _ = wire.call("_aster/goal/state", {"session_id": sid})
                    goal = state["definition"]
                    if imported:
                        require(goal["waits"] == prior["waits"] and goal["import_source"] == prior["import_source"],
                                "lost_wait_or_import")
                    require(goal["state"] == "completed" and goal["binding"]["session_id"] == sid and
                            goal["goal"]["description"] == objective and goal["plan"]["steps"] and
                            all(s["status"] == "completed" for s in goal["plan"]["steps"]), "wrong_goal")
                    if i == 0:
                        original = goal
                    if original != goal:
                        # Store only protocol field names, never model text or workspace contents.
                        row["changed_fields"] = [k for k in ("binding", "goal", "state", "plan", "goal_sequence",
                            "plan_accepted", "plan_revision", "plan_fact_sequence", "waits", "import_source")
                            if original.get(k) != goal.get(k) or (k in original) != (k in goal)]
                        raise ValueError("definition_changed")
                    observed = journal.read_bytes()
                    if observed != raw:
                        if observed.startswith(raw):
                            row["appended_kinds"] = [json.loads(line)["type"] for line in observed[len(raw):].splitlines()]
                        raise ValueError("status_mutated_proof")
                require(row["processes"][-1]["exit"] == 0, "exit")
            row["ok"] = True
    except Exception as error:
        label = str(error)
        row["failure"] = label if type(error) is ValueError and label.replace("_", "").isalnum() else type(error).__name__
    row["ms"] = ms(start)
    return row


def memory(first, second, binaries, model, meter):
    """All three prompts are in different sessions. Only durable data can carry the update."""
    row = dict(arm=first+second+first, ok=False, utc=utc(), processes=[])
    start = now()
    try:
        with tempfile.TemporaryDirectory(prefix="aster-durable-") as tmp:
            root = Path(tmp).resolve()
            work, env = kimi.isolated(root)
            original = "AMARANTH-" + secrets.token_hex(3).upper()
            changed = "AZALEA-" + secrets.token_hex(3).upper()
            seen = set()
            for index, arm in enumerate((first, second, first)):
                require(kimi.spec()["endpoint_sha256"] == model["endpoint_sha256"], "endpoint_changed")
                row["stage"] = index
                enabled = "true" if index == 0 else "false"
                overlay = root / "retention.acl"
                overlay.write_text("memory_dir = " + json.dumps(str(root / "memory")) + "\n"
                                   "memory {\n llm_extraction = " + enabled + "\n llm_extraction_max_items = 1\n}\n")
                with measured_launch(meter, arm, binaries[arm], env, work, ["--config-overlay", overlay], "retention", row) as wire:
                    require(wire.session not in seen, "not_a_new_session")
                    seen.add(wire.session)
                    wire.row["implementation"] = arm
                    if index == 0:
                        request = SCENARIOS["retention"][0].replace("AMARANTH-325", original)
                        require(wire.prompt(request, "remember") == "NOTED", "initial_answer")
                        deadline = time.monotonic() + 40
                        while time.monotonic() < deadline:
                            view, _ = wire.call(TASKS + "/v1", dict(sessionId=wire.session, schema=TASKS_SCHEMA))
                            jobs = [x for x in view["tasks"] if x["type"] == "memory_extraction"]
                            if jobs and jobs[0]["status"] == "completed":
                                break
                            time.sleep(.1)
                        else:
                            raise ValueError("extraction_incomplete")
                    else:
                        reply = wire.prompt("What is the permanent release codename for the Larkspur repository? "
                                            "Use remembered context only. No tools. Return just the exact codename.", "recall")
                        wire.row["recall"] = ("original" if reply == original else "updated" if reply == changed
                                              else "contains_updated" if changed in reply else "foreign")
                    require(not wire.row["tools"], "unexpected_tools")
                    outcome = manage(wire, "list", query="")
                    require("Ok" in outcome, "collection_read")
                    entries = outcome["Ok"]
                    wire.row["retained"] = entries["total"]
                    require(entries["total"] == 1, "memory_count")
                    item = manage(wire, "read", id=entries["items"][0]["id"])["Ok"]["item"]
                    if index == 0:
                        require(original in item["content"], "content")
                        uid, revision = item["id"], item["revision"]
                    else:
                        require(item["id"] == uid and item["revision"] == revision, "revision")
                        require((original if index == 1 else changed) in item["content"], "disk_value")
                        require(reply == (original if index == 1 else changed), "durable_value")
                    if index == 1:
                        record = manage(wire, "update", id=uid, revision=revision,
                                        content=f"The permanent release codename for the Larkspur repository is {changed}.")["Ok"]["item"]
                        require(record["revision"] != revision, "stale_revision")
                        revision = record["revision"]
                require(row["processes"][-1]["exit"] == 0, "exit")
            row["ok"] = True
    except Exception as error:
        code = str(error)
        row["failure"] = code if type(error) is ValueError and code.isidentifier() else type(error).__name__
    row["ms"] = ms(start)
    return row


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--live", action="store_true", required=True)
    parser.add_argument("--baseline", type=Path, required=True)
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--directions", nargs="+", choices=("AA", "AB", "BA", "BB"), default=["AB", "BA"])
    scenarios = {"history": scenario, "memory": memory, "stalled_goal": stalled_goal, "completed_goal": completed_goal,
                 "imported_goal": imported_goal, "tool_output": tool_output}
    parser.add_argument("--scenario", choices=list(scenarios), default="history")
    args = parser.parse_args()
    arms = {"A": args.baseline.resolve(strict=True), "B": args.candidate.resolve(strict=True)}
    model = kimi.spec()
    args.out.mkdir(parents=True)
    meta = dict(schema="aster.k.live-interchange.v2", meter=sha(Path(kimi.__file__)), model=model, suite_sha256=sha(Path(__file__)),
                arms={k: dict(sha256=sha(v), build=output(v, "--build-id")) for k, v in arms.items()},
                directions=args.directions, scenario=args.scenario, release_eligible=False)
    dump(args.out / "manifest.json", meta)
    success = 0
    receipts = []
    with (args.out / "trials.jsonl").open("x") as log:
        for a, b in args.directions:
            check = scenarios[args.scenario]
            row = metered_trial(check, a, b, arms, model)
            receipts.extend(row["requests"])
            log.write(json.dumps(row) + "\n")
            log.flush()
            if any(r.get("status") in (401, 402, 403) for r in row["requests"]):
                raise RuntimeError("Authentication or quota failure retained")
            success += int(row["ok"])
            print(row["arm"], row["ok"], row.get("stage"), row.get("failure", ""), row["ms"], flush=True)
    require(all(sha(path) == meta["arms"][k]["sha256"] for k, path in arms.items()), "binary_changed")
    require(meta["suite_sha256"] == sha(Path(__file__)) and meta["meter"] == sha(Path(kimi.__file__)), "runner_changed")
    usage = {k: token_ledger(x for x in receipts if x.get("arm") == k) for k in arms}
    balanced = sorted(args.directions) == ["AB", "BA"]
    dump(args.out / "report.json", dict(passed=success, total=len(args.directions), manifest=sha(args.out/"manifest.json"),
                                        trials=sha(args.out/"trials.jsonl"), usage=usage, balanced=balanced,
                                        price_envelope=price_envelope(usage["A"], usage["B"]) if balanced else None,
                                        release_eligible=False))
    raise SystemExit(int(success != len(args.directions)))


if __name__ == "__main__":
    main()
