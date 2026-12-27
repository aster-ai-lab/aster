"""Compare text export status, stderr, stdout and written file bytes.

Both arms read one baseline-created local transcript. Additional replay
variants are confined to the same temporary home. Never touch the clipboard.
"""
import argparse
from http.server import ThreadingHTTPServer
import json
from pathlib import Path
import tempfile
import threading

from candidate import dump
from live_cli import identity, require
import replay
from toolchain import EXE, sha
from tui_sessions import invoke


def check(clients, log):
    rows = []
    with tempfile.TemporaryDirectory(prefix="Aster export 中 ") as tmp, \
            ThreadingHTTPServer(("127.0.0.1", 0), replay.Model) as model:
        root = Path(tmp).resolve()
        work = root / "工作 目录"
        work.mkdir()
        env = replay.test_environment(root, model.server_port)
        model.requests = []
        threading.Thread(target=model.serve_forever, args=(.02,), daemon=True).start()
        try:
            response = invoke(clients["A"], ["-p", replay.QUESTION], work, env)
            require(response["status"] == 0 and response["stdout"] == "".join(replay.CHUNKS) + "\n",
                    "could not create replay session")
            files = list((root / ".aster" / "sessions").glob("*/*/updates.jsonl"))
            require(len(files) == 1, "expected one pager transcript")
            updates = files[0]
            sid = updates.parent.name
            requests = len(model.requests)
            require(sum(r.get("stream") is True for r in model.requests) == 1, "missing streamed request")

            def compare(case, args, expected=0, destination=None):
                records = {}
                original = sha(updates)
                for arm, client in clients.items():
                    if destination:
                        if case == "overwrite":
                            destination.write_bytes(b"existing contents" * 100)
                        else:
                            destination.unlink(missing_ok=True)
                            if destination.parent.is_dir() and not list(destination.parent.iterdir()):
                                destination.parent.rmdir()
                    run = invoke(client, ["export", *args], root, env)
                    if destination:
                        run["file"] = destination.read_bytes().hex() if destination.is_file() else None
                    records[arm] = run
                    require(sha(updates) == original, "export changed saved transcript")
                a, b = records["A"], records["B"]
                differences = [key for key in a if a[key] != b[key]]
                row = dict(case=case, arguments=args, differences=differences, **records)
                log.write(json.dumps(row, ensure_ascii=False) + "\n")
                log.flush()
                rows.append(row)
                print(case, differences or "ok", flush=True)
                require(a["status"] == expected, "unexpected baseline status")
                if destination:
                    require(a["file"] and bytes.fromhex(a["file"]) + b"\n" == stdout.encode("utf-8"),
                            "file does not correspond to stdout")
                return a["stdout"]

            stdout = compare("loopback-text", [sid])
            require("## User" in stdout and replay.QUESTION in stdout and "## Assistant" in stdout
                    and "".join(replay.CHUNKS) in stdout, "unexpected exported content")
            compare("relative", [sid, "folder 中文/out.md"], destination=root / "folder 中文" / "out.md")
            compare("home", [sid, "~/导出/output.md"], destination=root / "导出" / "output.md")
            target = root / "results.md"
            compare("overwrite", [sid, str(target)], destination=target)
            compare("missing-session", ["not-found"], 1)
            compare("missing-argument", [], 2)
            variants = {
                "multi-turn": [("user_message", "one"), ("user_message", "two"),
                               ("agent_message", "a "), ("agent_thought", "private thought"),
                               ("agent_message", "b"), ("user_message", "three"),
                               ("agent_message", "**Markdown**\n~~~k\nprint(42);\n~~~\n")],
                "context": [("user_message", "<fork-context>hidden</fork-context>\nshow this"),
                            ("agent_message", "reply")],
                "empty": [], "thought-only": [("agent_thought", "private thought")],
            }
            for name, parts in variants.items():
                with updates.open("w", encoding="utf-8", newline="\n") as file:
                    for tag, text in parts:
                        update = dict(sessionUpdate=tag + "_chunk", content=dict(type="text", text=text))
                        event = dict(timestamp=1798295296, method="session/update",
                                     params=dict(sessionId=sid, update=update))
                        file.write(json.dumps(event) + "\n")
                compare(name, [sid], 1 if name in ("empty", "thought-only") else 0)
            require(requests == len(model.requests), "export issued provider requests")
        finally:
            model.shutdown()
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("baseline", "candidate", "out"):
        parser.add_argument("--" + key, type=Path, required=True)
    args = parser.parse_args()
    clients = {arm: (folder / ("aster" + EXE)).resolve(strict=True)
               for arm, folder in (("A", args.baseline), ("B", args.candidate))}
    inputs = {key: identity(client) for key, client in clients.items()}
    args.out.mkdir(mode=0o700, parents=True)
    dump(args.out / "manifest.json", dict(schema="aster.k.tui-export.v1", arms=inputs,
         script=sha(Path(__file__)), fixture=sha(Path(replay.__file__)), comparison=__doc__, release_eligible=False))
    with (args.out / "trials.jsonl").open("x", encoding="utf-8", newline="\n") as log:
        rows = check(clients, log)
    require(inputs == {key: identity(client) for key, client in clients.items()}, "CLI pair changed")
    failed = [r["case"] for r in rows if r["differences"]]
    dump(args.out / "report.json", dict(manifest=sha(args.out / "manifest.json"),
         trials=sha(args.out / "trials.jsonl"), total=len(rows), passed=len(rows) - len(failed),
         failed=failed, same_pair=inputs["A"] == inputs["B"], release_eligible=False))
    if failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
