"""Check a real macOS workspace scan refusal and the next ACP turn."""

import argparse
import asyncio
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile


sys.dont_write_bytecode = True
driver = Path(__file__).resolve().parents[1] / "2026-12-02-tui-recovery-acceptance/replay.py"
spec = importlib.util.spec_from_file_location("recovery_driver", driver)
replay = importlib.util.module_from_spec(spec)
spec.loader.exec_module(replay)


class ScanFixture(replay.Fixture):
    def __init__(self, root, pair):
        super().__init__(root, pair / "aster", pair / "aster-acp", "scan-refusal")
        self.denied = self.workspace / ".fixture-trash"
        self.denied.mkdir()
        (self.workspace / "style.css").write_text(".test { color: blue; }\n", encoding="utf-8")

    def reply(self, payload):
        messages = payload["messages"]
        tools = {tool.get("function", {}).get("name") for tool in payload.get("tools", [])}
        if "bash" not in tools:
            return super().reply(payload)
        last = messages[-1]
        if last["role"] == "tool":
            return "Fixture tool finished."
        user = next(
            str(message.get("content"))
            for message in reversed(messages)
            if message["role"] == "user"
        )
        if "SCAN_REFUSAL" in user:
            self.denied.chmod(0)
            try:
                list(self.denied.iterdir())
            except PermissionError:
                return "bash", {"command": "grep -n color style.css"}, "before-scan"
            raise AssertionError("fixture directory is readable")
        if "AFTER_SCAN" in user:
            return "bash", {"command": "printf recovered >> follow-up.txt"}, "after-scan"
        return super().reply(payload)


def receipts(fixture, session):
    return [
        fact["payload"]["receipt"]
        for fact in replay.facts_at(fixture.log(session))
        if fact["type"] == "tool.result"
    ]


async def run(pair):
    with tempfile.TemporaryDirectory(prefix="aster-bash-scan-") as tmp:
        with ScanFixture(Path(tmp), pair) as fixture:
            async with replay.Wire(fixture, "scan") as wire:
                session = await wire.create(policy=False)
                try:
                    first, _ = await wire.prompt(session, "SCAN_REFUSAL Check the fixture CSS.")
                finally:
                    fixture.denied.chmod(0o700)
                before, = receipts(fixture, session)
                later, _ = await wire.prompt(session, "AFTER_SCAN Create the fixture marker once.")
                before, after = receipts(fixture, session)
                marker = fixture.workspace / "follow-up.txt"
                identity = [
                    subprocess.check_output([binary, "--build-id"], env=fixture.env, text=True).strip()
                    for binary in (fixture.cli, fixture.acp)
                ]
                result = {
                    "build_ids": identity,
                    "session": session,
                    "scan_turn": first,
                    "scan_receipt": before,
                    "next_turn": later,
                    "next_receipt": after,
                    "marker": marker.read_text(encoding="utf-8") if marker.exists() else None,
                }
                print(json.dumps(result, ensure_ascii=False, indent=2), flush=True)
                assert identity[0] == identity[1]
                assert before["outcome"] == "failed" and before["exit_code"] is None
                assert "failed to scan native sandbox workspace" in str(before["output"])
                assert before["effects"]["completeness"] == "complete"
                assert before["effects"].get("unresolved_external_operations", []) == []
                assert later["result"]["stopReason"] == "end_turn", later
                assert after["outcome"] == "succeeded" and result["marker"] == "recovered"
                assert not fixture.handlers, fixture.handlers


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("pair", type=Path)
    asyncio.run(run(parser.parse_args().pair.resolve()))
