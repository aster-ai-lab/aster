"""Verify the released ACP worktree tool and mutation gate in disposable Git fixtures."""

import argparse
import asyncio
import importlib.util
import json
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile


sys.dont_write_bytecode = True
previous = Path(__file__).resolve().parents[1] / "2026-12-02-tui-recovery-acceptance" / "replay.py"
spec = importlib.util.spec_from_file_location("prior_replay", previous)
replay = importlib.util.module_from_spec(spec)
spec.loader.exec_module(replay)
NAME = "temporary-aster-worktree"


class Fixture(replay.Fixture):
    def __init__(self, root, pair, mode, path_kind):
        super().__init__(root, pair / "aster", pair / "aster-acp", mode)
        self.path_kind = path_kind
        self.target = NAME if path_kind == "inside" else str(self.root / NAME)
        self.step = 0
        self.git_checks = []
        self.tool_responses = []
        self.git("init", "--initial-branch=main")
        self.git("config", "user.email", "fixture@example.invalid")
        self.git("config", "user.name", "Worktree fixture")
        self.git("add", "source.txt")
        self.git("commit", "-m", "Initial fixture")
        if mode == "remove":
            self.git("worktree", "add", "-b", NAME, self.target)

    def git(self, *args):
        env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(self.home), "GIT_CONFIG_NOSYSTEM": "1"}
        return subprocess.check_output(["git", *args], cwd=self.workspace, env=env, text=True, stderr=subprocess.PIPE)

    def reply(self, payload):
        messages = payload["messages"]
        advertised = {tool.get("function", {}).get("name") for tool in payload.get("tools", [])}
        if not {"git", "bash"} <= advertised:
            return "Worktree fixture"
        self.tool_responses.append([m.get("content") for m in messages if m["role"] == "tool"])
        self.step += 1
        if self.step == 1:
            args = {"command": "worktree", "subcommand": self.mode, "path": self.target}
            if self.mode == "create":
                args["name"] = NAME
            return "git", args, f"fixture-{self.mode}"
        if self.step == 2:
            target = (self.workspace / self.target).resolve()
            listings = self.git("worktree", "list", "--porcelain")
            branch = self.git("-C", self.target, "branch", "--show-current").strip() if target.exists() else None
            self.git_checks.append({"is_directory": target.is_dir(), "registered": str(target) in listings, "branch": branch})
            path = shlex.quote(self.target)
            existence = f"test -d {path}" if self.mode == "create" else f"test ! -e {path}"
            independent = f" && git -C {path} branch --show-current" if self.mode == "create" else ""
            return "bash", {"command": existence + independent, "timeout": 15000}, "fixture-verification"
        return f"WORKTREE-{self.mode.upper()}-ANSWER"


async def verify(pair, mode, path_kind):
    with tempfile.TemporaryDirectory(prefix="aster-worktree-release-", dir="/private/tmp") as tmp:
        with Fixture(Path(tmp), pair, mode, path_kind) as fixture:
            async with replay.Wire(fixture, "worktree") as wire:
                opened, _ = await wire.require(
                    "session/new", cwd=str(fixture.workspace), mcpServers=[],
                    _meta={"asterHost": {"completionPolicy": "contract_enforced"}},
                )
                response, _ = await wire.prompt(opened["sessionId"], f"Perform and verify the fixture {mode}.")
            return {
                "method": mode, "target": path_kind, "response": response,
                "wire": wire.packets, "git_checks": fixture.git_checks,
                "model_tool_responses": fixture.tool_responses, "fixture_errors": fixture.handlers,
                "final_paths": fixture.git("worktree", "list", "--porcelain"),
            }


def passed(case):
    created = case["method"] == "create"
    expected = [{"is_directory": created, "registered": created, "branch": NAME if created else None}]
    calls = [
        message.get("params", {}).get("update", {}) for message in case["wire"]
        if message.get("method") == "session/update"
    ]
    settled = [call for call in calls if call.get("sessionUpdate") == "tool_call_update" and call.get("status") == "completed"]
    return (
        case["response"].get("result", {}).get("stopReason") == "end_turn"
        and case["git_checks"] == expected and len(settled) == 2 and not case["fixture_errors"]
    )


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--pair", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    ids = [subprocess.check_output([args.pair / name, "--build-id"], text=True).strip() for name in ("aster", "aster-acp")]
    assert ids[0] == ids[1]
    report = {"build_id": ids[0], "cases": []}
    for mode, location in (("create", "inside"), ("remove", "inside"), ("create", "sibling"), ("remove", "sibling")):
        try:
            case = asyncio.run(verify(args.pair, mode, location))
        except (AssertionError, TimeoutError, OSError) as error:
            case = {"method": mode, "target": location, "fixture_error": repr(error), "observed": False}
        else:
            case["observed"] = passed(case)
        report["cases"].append(case)
        args.out.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        print(mode, location, case["observed"], case.get("response", case.get("fixture_error")), flush=True)
    return int(not all(case["observed"] for case in report["cases"]))


if __name__ == "__main__":
    raise SystemExit(main())
