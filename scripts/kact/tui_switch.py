"""Verify both CLI upgrade directions against one synthetic on-disk session."""
import argparse
from datetime import datetime
from http.server import ThreadingHTTPServer
import json
from pathlib import Path
import subprocess
import tempfile
import threading

from candidate import dump
from live_cli import identity, require
import replay
from toolchain import EXE
from tui_cli_checks import digest, read_uuid, unique


def stored_turns(home, work, sid, count, long_path):
    matches = list((home / ".aster/sessions").glob(f"*/{sid}/summary.json"))
    require(len(matches) == 1, "missing or duplicate local projection")
    directory = matches[0].parent
    if long_path:
        require((directory.parent / ".cwd").read_bytes() == str(work).encode(), "missing workspace marker")
    summary = json.loads(matches[0].read_bytes(), object_pairs_hook=unique)
    require(summary.pop("info") == dict(id=sid, cwd=str(work)), "wrong workspace or session")
    require(summary.pop("grok_home") == str(home / ".aster"), "wrong session home")
    updates = [json.loads(line, object_pairs_hook=unique)
               for line in (directory / "updates.jsonl").read_bytes().splitlines()]
    require(summary["num_messages"] == len(updates), "incorrect update count")
    usage = json.loads((directory / "usage.json").read_bytes(), object_pairs_hook=unique)
    require(usage.pop("sessionId") == sid and usage["session"]["turnCount"] == count
            and len(usage["turns"]) == count, "lost usage")
    for node, fields in [(summary, ("created_at", "updated_at", "last_active_at")),
                         (usage, ("updatedAt",)), *((turn, ("endedAt",)) for turn in usage["turns"])]:
        for key in fields:
            require(datetime.fromisoformat(node.pop(key)).tzinfo is not None, f"invalid time {key}")
    prompts = {}
    for event in updates:
        params = event["params"]
        require(params.pop("sessionId") == sid and type(event.pop("timestamp")) is int, "invalid update")
        if "_meta" in params:
            meta = params["_meta"]
            key = read_uuid(meta["promptId"])
            meta["promptId"] = prompts.setdefault(key, len(prompts))
            for field in ("agentTimestampMs", "turnStartMs"):
                require(type(meta.pop(field)) is int, f"invalid {field}")
    require(len(prompts) == count, "lost or repeated prompt")
    return digest([summary, updates, usage])


def crossover(order, binaries, long_path):
    with tempfile.TemporaryDirectory(prefix="Aster 会话 ") as tmp, \
            ThreadingHTTPServer(("127.0.0.1", 0), replay.Model) as server:
        server.requests = []
        home = Path(tmp).resolve()
        root = home / ("工作区 " * 12 + "Project" if long_path else "工作区 Project")
        root.mkdir()
        env = replay.test_environment(home, server.server_port)
        threading.Thread(target=server.serve_forever, args=(0.02,), daemon=True).start()
        try:
            sid = None
            expected = []
            records = []
            for index, arm in enumerate(order):
                question = f"Turn {index + 1}: {replay.QUESTION}"
                flags = [] if not sid else (["--resume", sid] if index == 1 else ["--continue"])
                if index == 3:
                    flags = ["--resume", "  MOCK/Gpt  "]
                run = subprocess.run([binaries[arm], *flags, "-p", question, "--output-format", "json"],
                                     cwd=root, env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=45)
                expected_error = f"Resuming session {sid} (matched by title)\n".encode() if index == 3 else b""
                require(not run.returncode and run.stderr == expected_error, f"{arm}/{index}: CLI error {run.returncode}")
                result = json.loads(run.stdout, object_pairs_hook=unique)
                current = read_uuid(result["sessionId"])
                require(not sid or sid == current, f"{arm}/{index}: session changed")
                sid = current
                require(result["stopReason"] == "end_turn" and result["text"] == "".join(replay.CHUNKS),
                        f"{arm}/{index}: unexpected reply")
                expected.append(("user", question))
                calls = [r for r in server.requests if r.get("stream") is True]
                require(len(calls) == index + 1, f"{arm}/{index}: duplicate or missing request")
                messages = [(m["role"], m["content"]) for m in calls[-1]["messages"] if m["role"] != "system"]
                require(messages == expected, f"{arm}/{index}: wrong history")
                expected.append(("assistant", result["text"]))
                records.append(stored_turns(home, root, sid, index + 1, long_path))
            return dict(order=order, turns=len(order), history_messages=len(expected),
                        long_path=long_path, projection_sha256=records)
        finally:
            server.shutdown()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("baseline", "candidate", "out"):
        parser.add_argument("--" + name, type=Path, required=True)
    args = parser.parse_args()
    clients = {arm: (folder / ("aster" + EXE)).resolve(strict=True)
               for arm, folder in (("A", args.baseline), ("B", args.candidate))}
    inputs = {key: identity(client) for key, client in clients.items()}
    require(inputs["A"] != inputs["B"], "Expected two distinct pairs")
    args.out.mkdir(parents=True)
    results = []
    for long_path in (False, True):
        reference = crossover("AAAA", clients, long_path)
        results.append(reference)
        for order in ("ABAB", "BABA"):
            try:
                trial = crossover(order, clients, long_path)
                require(reference["projection_sha256"] == trial["projection_sha256"], "stored records differ")
                results.append(trial)
            except (OSError, ValueError, KeyError, subprocess.TimeoutExpired) as error:
                results.append(dict(order=order, long_path=long_path, error=str(error)))
    require(inputs == {key: identity(client) for key, client in clients.items()}, "Changed CLI pair")
    dump(args.out / "report.json", dict(inputs=inputs, trials=results, release_eligible=False))
    print(results)
    if any("error" in row for row in results):
        raise SystemExit(1)
