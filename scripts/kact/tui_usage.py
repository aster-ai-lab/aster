"""Compare usage exit status and exact stdout/stderr on isolated local session files.

Each client receives identical synthetic usage ledgers. Verify the complete
session tree after each invocation, including file contents and write times.
No model, user profile, ACP override, or display normalization is used.
"""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile

from candidate import dump
from live_cli import identity, require
from replay import test_environment
from toolchain import EXE, sha


ID = "ca6b187a-a5ef-4bf1-abdd-5e88b6ed4921"
LEDGER = {
    "sessionId": ID, "updatedAt": "2026-11-03T06:07:08Z",
    "session": {
        "modelCalls": 5, "turnCount": 2, "inputTokens": 400, "outputTokens": 60,
        "totalTokens": 460, "reasoningTokens": 12, "cacheCreationTokens": 29,
        "cachedReadTokens": 178, "costUsdTicks": 582, "usageIsIncomplete": True,
        "primaryModelId": "mock/高级",
        "modelUsage": {
            "mock/高级": {"inputTokens": 300, "modelCalls": 4, "costIsPartial": True},
            "a": {"outputTokens": 4, "costUsdTicks": 0, "modelCalls": 1},
        },
    },
    "turns": [
        {"turnNumber": 1, "endedAt": "2026-11-03T01:02:03Z", "inputTokens": 100,
         "outputTokens": 4, "totalTokens": 104, "modelCalls": 1},
        {"turnNumber": 7, "endedAt": "2026-11-03T06:07:08Z", "inputTokens": 300,
         "outputTokens": 56, "totalTokens": 356, "modelCalls": 4, "costIsPartial": True},
    ],
}
# A missing usage.json differs from a missing persisted session. Both differ
# from a directory with a usage.json but no summary.json.
FILES = {
    ID: LEDGER,
    "无 标题": {"turns": [{"turnNumber": 0, "totalTokens": 2}]},
    "empty": {},
    "missing-file": None,
    "blank": " \n\t",
    "broken": "{",
    "bad-counter": {"session": {"inputTokens": "5"}},
    "ambiguous": LEDGER,
    "no-summary": LEDGER,
}
CASES = {
    "all": ([ID], 0),
    "turn": ([ID, "7"], 0),
    "explicit-plus": ([ID, "+7"], 0),
    "unicode": (["无 标题"], 0),
    "zero": (["无 标题", "0"], 0),
    "defaults": (["empty"], 0),
    "missing-turn": ([ID, "2"], 1),
    "last-u32": ([ID, "4294967295"], 1),
    "missing-session": (["missing"], 1),
    "no-summary": (["no-summary"], 1),
    "missing-usage": (["missing-file"], 1),
    "blank": (["blank"], 1),
    "ambiguous": (["ambiguous"], 1),
    "invalid-id": (["../outside"], 1),
    "missing-id": ([], 2),
    "non-number": ([ID, "other"], 2),
    "overflow": ([ID, "4294967296"], 2),
    "negative": ([ID, "-1"], 2),
    "extra": ([ID, "1", "7"], 2),
    "broken-json": (["broken"], 1),
    "bad-counter": (["bad-counter"], 1),
    "help": (["--help"], 0),
}


def seed(root):
    for bucket in ("工作 区", "second"):
        for name, data in FILES.items():
            if bucket == "second" and name != "ambiguous":
                continue
            directory = root / bucket / name
            directory.mkdir(parents=True)
            if name != "no-summary":
                (directory / "summary.json").write_bytes(b"{}")
            if data is not None:
                body = data if isinstance(data, str) else json.dumps(data, ensure_ascii=False)
                (directory / "usage.json").write_bytes(body.encode("utf-8"))


def snapshot(root):
    return {file.relative_to(root): (file.stat().st_mtime_ns, sha(file) if file.is_file() else None)
            for file in root.rglob("*")}


def measure(client, args):
    with tempfile.TemporaryDirectory(prefix="aster usage 只读 ") as folder:
        home = Path(folder).resolve()
        env = test_environment(home, 1)
        sessions = home / ".aster" / "sessions"
        seed(sessions)
        before = snapshot(sessions)
        run = subprocess.run([client, "usage", *args], cwd=home, env=env, stdin=subprocess.DEVNULL,
                             capture_output=True, timeout=30)
        return dict(exit=run.returncode, stdout=run.stdout.decode("utf-8"), stderr=run.stderr.decode("utf-8"),
                    unchanged=before == snapshot(sessions))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("baseline", "candidate", "out"):
        parser.add_argument("--" + name, type=Path, required=True)
    args = parser.parse_args()
    clients = {arm: (folder / ("aster" + EXE)).resolve(strict=True)
               for arm, folder in (("A", args.baseline), ("B", args.candidate))}
    inputs = {arm: identity(client) for arm, client in clients.items()}
    args.out.mkdir(parents=True, mode=0o700)
    dump(args.out / "manifest.json", dict(schema="aster.k.tui-usage.v1", arms=inputs,
         cases=CASES, files=FILES, script=sha(Path(__file__)), comparison=__doc__, release_eligible=False))
    failed = []
    with (args.out / "trials.jsonl").open("x", encoding="utf-8", newline="\n") as trials:
        for name, (argv, expected) in CASES.items():
            row = {}
            for arm, client in clients.items():
                try:
                    row[arm] = measure(client, argv)
                except (subprocess.TimeoutExpired, UnicodeDecodeError) as exc:
                    row[arm] = dict(error=type(exc).__name__)
            diff = [key for key in ("exit", "stdout", "stderr") if row["A"].get(key) != row["B"].get(key)]
            for arm, run in row.items():
                if run.get("exit") != expected or not run.get("unchanged"):
                    diff.append(arm + "-contract")
            if diff:
                failed.append(name)
            row.update(case=name, differences=diff, equal=not diff)
            print(name, diff or "ok", flush=True)
            trials.write(json.dumps(row, ensure_ascii=False) + "\n")
            trials.flush()
    require(inputs == {arm: identity(client) for arm, client in clients.items()}, "CLI pair changed during test")
    dump(args.out / "report.json", dict(manifest=sha(args.out / "manifest.json"),
         trials=sha(args.out / "trials.jsonl"), total=len(CASES), passed=len(CASES) - len(failed), failed=failed,
         same_pair=inputs["A"] == inputs["B"], release_eligible=False))
    if failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
