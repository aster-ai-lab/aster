"""Exercise the paired CLI's real ACP with a deterministic local model."""

import argparse
import asyncio
import json
from pathlib import Path
import runpy
import subprocess
import tempfile
import threading


recovery = runpy.run_path(
    str(Path(__file__).resolve().parent.parent / "2026-12-02-tui-recovery-acceptance/replay.py")
)
TITLE = "检查会话冷恢复"
SUGGESTION = "要验证取消后重新打开吗？"
FIRST = "请检查会话冷恢复的路径。"
FIRST_REPLY = "已检查冷恢复路径。下一步可以测试取消后重新打开。"
SECOND = "也检查会话列表。"
THIRD = "最后检查命令行。"


class Fixture(recovery["Fixture"]):
    def __init__(self, root, pair):
        self.suggest_entered = threading.Event()
        self.suggest_release = threading.Event()
        self.hold_suggestion = False
        self.title_requests = []
        self.suggestion_requests = []
        super().__init__(root, pair / "aster", pair / "aster-acp", "task-title")

    def reply(self, payload):
        messages = payload["messages"]
        system = str(messages[0]["content"])
        user = str(messages[-1]["content"])
        if "generating the session title" in system:
            self.title_requests.append(user)
            return "session_title", {"session_title": TITLE}, "fixture-title"
        if "You suggest optional next questions" in system:
            self.suggestion_requests.append(user)
            if self.hold_suggestion:
                self.suggest_entered.set()
                assert self.suggest_release.wait(4), "stale suggestion was not released"
            result = {"primary": SUGGESTION, "alternatives": []}
            tools = payload.get("tools") or []
            if tools:
                return tools[0]["function"]["name"], result, "fixture-suggestion"
            return json.dumps(result, ensure_ascii=False)
        if user == FIRST:
            assert self.finished.wait(5), "the first turn finished before the title"
            return FIRST_REPLY
        if user in [SECOND, THIRD]:
            return "已按要求检查。"
        return super().reply(payload)


class TerminalWire(recovery["Wire"]):
    async def __aenter__(self):
        self.stderr = (self.fixture.root / (self.label + ".stderr")).open("wb")
        self.proc = await asyncio.create_subprocess_exec(
            str(self.fixture.acp), "--config", str(self.fixture.config),
            "--cwd", str(self.fixture.workspace), stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE, stderr=self.stderr, env=self.fixture.env,
        )
        await self.require("initialize", protocolVersion=1, clientCapabilities={},
                           _meta={"aster/terminalMarkdown": True})
        return self


def prompt_params(session, text):
    return {"sessionId": session, "prompt": [{"type": "text", "text": text}]}


def automatic_title(packet, session):
    if packet.get("method") != "_aster/session_notification":
        return None
    params = packet["params"]
    update = params["update"]
    if params["sessionId"] == session and update["sessionUpdate"] == "session_summary_generated":
        assert "aster/titleIsManual" not in params.get("_meta", {})
        return update["session_summary"]
    return None


async def receive_title(wire, session, prompt_id):
    while line := await asyncio.wait_for(wire.proc.stdout.readline(), 10):
        packet = json.loads(line)
        assert packet.get("id") != prompt_id, "the main prompt resolved before the title"
        if automatic_title(packet, session):
            return packet
    raise AssertionError("ACP closed before the title")


async def verify(fixture, previous):
    async with TerminalWire(fixture, "live") as wire:
        session = await wire.create(policy=False)
        blank, _ = await wire.require("_aster/suggestPrompt", sessionId=session, generation=0)
        assert blank == {"generation": 0, "suggestion": None}, blank
        first_id = await wire.send("session/prompt", prompt_params(session, FIRST))
        title_packet = await receive_title(wire, session, first_id)
        assert automatic_title(title_packet, session) == TITLE
        assert FIRST in fixture.title_requests[0]
        fixture.finished.set()
        done, notes = await wire.receive(first_id)
        assert done["result"]["stopReason"] == "end_turn", done
        assert FIRST_REPLY in recovery["notes_text"](notes), notes
        suggestion, _ = await wire.require("_aster/suggestPrompt", sessionId=session, generation=1)
        assert suggestion == {"generation": 1, "suggestion": SUGGESTION}, suggestion
        assert FIRST in fixture.suggestion_requests[0] and FIRST_REPLY in fixture.suggestion_requests[0]
        duplicate, _ = await wire.require("_aster/suggestPrompt", sessionId=session, generation=2)
        assert duplicate == {"generation": 2, "suggestion": None}, duplicate

        second, _ = await wire.require("session/prompt", **prompt_params(session, SECOND))
        assert second["stopReason"] == "end_turn", second
        fixture.hold_suggestion = True
        pending = await wire.send("_aster/suggestPrompt", {"sessionId": session, "generation": 3})
        assert await asyncio.to_thread(fixture.suggest_entered.wait, 5)
        third, _ = await wire.require("session/prompt", **prompt_params(session, THIRD))
        assert third["stopReason"] == "end_turn", third
        fixture.suggest_release.set()
        stale, _ = await wire.receive(pending)
        assert stale["result"] == {"generation": 3, "suggestion": None}, stale
        assert len(fixture.title_requests) == 1, fixture.title_requests
        status, _ = await wire.require("session/prompt", **prompt_params(session, "/goal status"))
        assert status["stopReason"] == "end_turn", status
        local_only, _ = await wire.require("_aster/suggestPrompt", sessionId=session, generation=4)
        assert local_only == {"generation": 4, "suggestion": None}, local_only

    async with TerminalWire(fixture, "cold") as wire:
        _, cold_notes = await wire.load(session)
        titles = [title for p in cold_notes if (title := automatic_title(p, session))]
        assert titles == [TITLE], titles
        catalog, _ = await wire.require("_aster/session/list", cwd=str(fixture.workspace), query=TITLE)
        assert [(row["id"], row["summary"], row["firstPrompt"]) for row in catalog["sessions"]] == [
            (session, TITLE, FIRST)
        ], catalog
        blank, _ = await wire.require("_aster/suggestPrompt", sessionId=session, generation=5)
        assert blank == {"generation": 5, "suggestion": None}, blank

    previous_read_existing_session = None
    if previous:
        fixture.acp = previous / "aster-acp"
        async with TerminalWire(fixture, "rollback") as wire:
            _, notes = await wire.load(session)
            previous_read_existing_session = FIRST_REPLY in recovery["notes_text"](notes)
            assert previous_read_existing_session, notes

    assert not fixture.handlers, fixture.handlers
    return {
        "automatic_title_before_first_prompt_return": TITLE,
        "automatic_title_after_cold_load": titles[0],
        "catalog_first_prompt": catalog["sessions"][0]["firstPrompt"],
        "generated_suggestion": suggestion,
        "idle_without_turn": duplicate,
        "stale_after_new_turn": stale["result"],
        "local_only_turn": local_only,
        "previous_read_existing_session": previous_read_existing_session,
        "ordinary_model_turns": 3,
        "title_model_calls": len(fixture.title_requests),
        "suggestion_model_calls": len(fixture.suggestion_requests),
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("pair", type=Path)
    parser.add_argument("--previous", type=Path)
    args = parser.parse_args()
    pair = args.pair.resolve()
    build_ids = {name: subprocess.check_output([pair / name, "--build-id"], text=True).strip()
                 for name in ("aster", "aster-acp")}
    assert build_ids["aster"] == build_ids["aster-acp"], build_ids
    with tempfile.TemporaryDirectory(prefix="aster-task-title-") as temp:
        with Fixture(Path(temp), pair) as fixture:
            result = asyncio.run(verify(fixture, args.previous.resolve() if args.previous else None))
    print(json.dumps({"build_ids": build_ids, **result}, ensure_ascii=False, indent=2))
