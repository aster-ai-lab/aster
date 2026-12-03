"""Inspect typed tool cells through the paired ACP before and after a prefix fork."""

import argparse
import asyncio
import json
from pathlib import Path
import subprocess
import tempfile
import uuid

from worktree_release import replay


class Fixture(replay.Fixture):
    def __init__(self, root, cli, acp, mode):
        super().__init__(root, cli, acp, mode)
        self.steps = {"source": 0, "child": 0}
        self.foreground_requests = 0

    def reply(self, payload):
        history = payload["messages"]
        advertised = {tool["function"]["name"] for tool in payload.get("tools", [])}
        if {"read", "bash"} <= advertised:
            self.foreground_requests += 1
            user = next(item.get("content", "") for item in reversed(history) if item["role"] == "user")
            if "FORK TOOL HISTORY" in user:
                self.steps["source"] += 1
                if self.steps["source"] == 1:
                    return "read", {"file_path": "source.txt"}, "fork-read"
                if self.steps["source"] == 2:
                    return "bash", {"command": "printf 'typed failure'; exit 7"}, "fork-failed-bash"
                return "FORK-SEED-ANSWER"
            if "VERIFY NEW TOOL" in user:
                self.steps["child"] += 1
                if self.steps["child"] == 1:
                    return "bash", {"command": "printf 'child tool output'"}, "new-child-bash"
                return "FORK-CHILD-COMPLETED"
        return "FORK-FIXTURE-SUMMARY-OR-REPLY"


async def page(wire, session):
    response, _ = await wire.require(
        "_aster/session/transcript/page/v1", schema="aster.acp.session-transcript-page.v1",
        sessionId=session, operationId=str(uuid.uuid4()), cwd=str(wire.fixture.workspace), limit=50,
    )
    return response["page"]


async def turn(wire, session, prompt):
    response, _ = await wire.prompt(session, prompt)
    assert response.get("result", {}).get("stopReason") == "end_turn", response


async def verify(pair, compact):
    with tempfile.TemporaryDirectory(prefix="aster-fork-release-", dir="/private/tmp") as tmp:
        with Fixture(Path(tmp), pair / "aster", pair / "aster-acp", "fork") as fixture:
            async with replay.Wire(fixture, "fork") as wire:
                source = await wire.create(policy=False)
                if compact == "before":
                    for prompt in ["Initial note", "Another note"]:
                        await turn(wire, source, prompt)
                    await wire.require("_aster/compact_conversation", sessionId=source)
                for prompt in ["FORK TOOL HISTORY", "Continue without tools"]:
                    await turn(wire, source, prompt)
                if compact == "after":
                    await wire.require("_aster/compact_conversation", sessionId=source)
                    await turn(wire, source, "Continue after compact without tools")
                before = await page(wire, source)
                boundary = next(entry for entry in reversed(before["entries"]) if entry["kind"] == "turn_complete")
                child = str(uuid.uuid4())
                requests_before_fork = fixture.foreground_requests
                result, _ = await wire.require(
                    "_aster/session/fork/prefix/v1", schema="aster.acp.session-prefix-fork.v1",
                    sessionId=source, operationId=str(uuid.uuid4()), request={
                        "boundary_entry_id": boundary["entry_id"], "expected_cut": before["source_cut"],
                        "target_session_id": child, "expected_workspace": str(fixture.workspace),
                    },
                )
                assert result["childId"] == child, result
                child_page = await page(wire, child)
                source_after = await page(wire, source)
            async with replay.Wire(fixture, "fork-reopen") as wire:
                _, replay_packets = await wire.load(child)
                reopened = await page(wire, child)
                requests_after_reopen = fixture.foreground_requests
                await turn(wire, child, "VERIFY NEW TOOL")
                after_new_tool = await page(wire, child)
                _, _ = await wire.load(source)
                source_after_child_run = await page(wire, source)
            return {
                "compact": compact, "before": before, "child": child_page, "source_after": source_after,
                "reopened": reopened, "fork_result": result, "replay_packets": replay_packets,
                "after_new_tool": after_new_tool, "source_after_child_run": source_after_child_run,
                "requests_before_fork": requests_before_fork, "requests_after_reopen": requests_after_reopen,
                "fixture_errors": fixture.handlers,
            }


def tool_payloads(page):
    return [entry["payload"] for entry in page["entries"] if entry["kind"] == "tool"]


def check(case):
    before = case["before"]
    after = [case["child"], case["reopened"]]
    tools = tool_payloads(before)
    calls = {call["name"]: call for tool in tools for call in tool["calls"]}
    read = calls.get("read", {})
    bash = calls.get("bash", {})
    read_id, bash_id = read.get("id"), bash.get("id")
    outcomes = {result["tool_call_id"]: result for tool in tools for result in tool["results"]}
    terminal_ids = {
        (update["toolCallId"], update["status"])
        for packet in case["replay_packets"]
        if (update := packet.get("params", {}).get("update", {})).get("sessionUpdate") == "tool_call_update"
        and update.get("status") in {"completed", "failed"}
    }
    child_tools = tool_payloads(case["after_new_tool"])
    last = child_tools[-1] if child_tools else {"calls": [{}], "results": [{}]}
    new_call, new_result = last["calls"][0], last["results"][0]
    return (
        before == case["source_after"] == case["source_after_child_run"]
        and all(any(entry["kind"] == "compaction" for entry in page["entries"]) == (case["compact"] != "none") for page in [before, *after])
        and case["requests_before_fork"] == case["requests_after_reopen"]
        and read.get("args") == {"file_path": "source.txt"}
        and bash.get("args") == {"command": "printf 'typed failure'; exit 7"}
        and outcomes.get(read_id, {}).get("ok") is True
        and "input" in outcomes[read_id]["output"]
        and outcomes.get(bash_id, {}).get("ok") is False
        and "typed failure" in outcomes[bash_id]["output"]
        and all(tool_payloads(page) == tools for page in after)
        and {(read_id, "completed"), (bash_id, "failed")} <= terminal_ids
        and child_tools[:-1] == tools and new_call.get("name") == "bash"
        and new_call.get("id") == new_result.get("tool_call_id") and new_result.get("ok") is True
        and new_result.get("output") == "child tool output"
        and not case["fixture_errors"]
    )


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--pair", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    ids = [subprocess.check_output([args.pair / name, "--build-id"], text=True).strip() for name in ("aster", "aster-acp")]
    assert ids[0] == ids[1]
    report = {"build_id": ids[0], "cases": []}
    for compact in ("none", "before", "after"):
        try:
            case = asyncio.run(verify(args.pair, compact))
        except (AssertionError, TimeoutError, OSError) as error:
            case = {"compact": compact, "fixture_error": repr(error), "observed": False}
        else:
            case["observed"] = check(case)
        report["cases"].append(case)
        args.out.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        print("compacted", compact, "passed", case["observed"], case.get("fixture_error", ""), flush=True)
    return int(not all(case["observed"] for case in report["cases"]))


if __name__ == "__main__":
    raise SystemExit(main())
