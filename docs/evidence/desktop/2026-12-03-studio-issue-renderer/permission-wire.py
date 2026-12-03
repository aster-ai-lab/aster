import asyncio
import importlib.util
import json
import pathlib
import sys
import tempfile

source = pathlib.Path(sys.argv[1])
dist = pathlib.Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("aster_recovery_replay", source)
replay = importlib.util.module_from_spec(spec)
spec.loader.exec_module(replay)
fixture_contents = "in-workspace-read-proof-339"

class PermissionFixture(replay.Fixture):
    def reply(self, payload):
        messages = payload["messages"]
        system = str(messages[0]["content"])
        if any(text in system for text in (
            "generating the session title", "extract durable, reusable memory", "pre-analysis assistant"
        )):
            return super().reply(payload)
        if not any("ISSUE_339_REAL_READ" in str(m.get("content", "")) for m in messages if m["role"] == "user"):
            return super().reply(payload)
        results = [str(m.get("content")) for m in messages if m["role"] == "tool"]
        if not results:
            return "read", {"file_path": str(self.workspace / "source.txt")}, "issue-339-read"
        self.read_results = results
        return "Read fixture verified." if any(fixture_contents in result for result in results) else "Read fixture failed."

async def main(fixture):
    (fixture.workspace / "source.txt").write_text(fixture_contents, encoding="utf-8")
    async with replay.Wire(fixture, "permission-wire") as wire:
        session = await wire.create(policy=False)
        _, modes = await wire.require("session/set_mode", sessionId=session, modeId="yolo")
        response, updates = await wire.prompt(session, "ISSUE_339_REAL_READ. Read the supplied fixture only.")
        assert not fixture.handlers, fixture.handlers
        assert "result" in response, response
        assert any(fixture_contents in r for r in fixture.read_results), fixture.read_results
        assert "Read fixture verified." in json.dumps(updates), updates
        assert not any(u.get("method") == "session/request_permission" for u in updates), updates
        current_mode = [
            u["params"]["update"] for u in modes
            if u.get("params", {}).get("update", {}).get("sessionUpdate") == "current_mode_update"
        ]
        assert current_mode == [{"sessionUpdate": "current_mode_update", "currentModeId": "yolo"}], current_mode
        return {
            "artifact": (dist / "BUILD_ID").read_text(encoding="utf-8").strip(),
            "session_mode_updates": current_mode,
            "tool_proof": fixture.read_results,
            "turn_result": response["result"],
            "permission_requests": 0,
        }

with tempfile.TemporaryDirectory(prefix="aster-issue-339-read-") as temp:
    with PermissionFixture(pathlib.Path(temp), dist / "aster", dist / "aster-acp", "permission") as fixture:
        print(json.dumps(asyncio.run(main(fixture)), ensure_ascii=False, indent=2))
