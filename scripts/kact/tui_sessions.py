"""Run both installed CLIs on one real local history plus controlled pager rows.

The baseline owns fixture creation. Both arms see the same UUIDs, paths, dates
and transcripts. Compare stdout, stderr and status separately without rewriting
remote-search diagnostics. A strict mismatch always makes this probe fail.
"""
import argparse
from http.server import ThreadingHTTPServer
import json
from pathlib import Path
import subprocess
import tempfile
import threading
import uuid

from candidate import dump
from live_cli import identity, require
import replay
from toolchain import EXE, sha

PROMPT = "Inventory needle 中文"


def invoke(client, args, work, env):
    result = subprocess.run([client, *args], cwd=work, env=env, timeout=30,
                            stdin=subprocess.DEVNULL, capture_output=True)
    return dict(status=result.returncode, stdout=result.stdout.decode("utf-8"),
                stderr=result.stderr.decode("utf-8"))


def populate(root, work, env, client):
    run = invoke(client, ["-p", PROMPT], work, env)
    require(run["status"] == 0 and not run["stderr"] and run["stdout"] == "".join(replay.CHUNKS) + "\n",
            "could not create loopback session")
    files = list((root / ".aster" / "sessions").glob("*/*/summary.json"))
    require(len(files) == 1, "expected one actual pager summary")
    original = json.loads(files[0].read_text(encoding="utf-8"))
    sid = original["info"]["id"]
    require(files[0].parent.name == sid and original["info"]["cwd"] == str(work), "wrong session identity")
    # The same last-active instant appears in two groups. Deliberately give
    # the newest updated_at to the oldest last_active_at row.
    rows = [
        dict(worktree_label="Beta", generated_title="  终" + "文" * 52 + "  ", title_is_manual=True),
        dict(worktree_label="Alpha", generated_title="  ", session_summary="Visible fallback"),
        dict(hidden=True, generated_title="Hidden record"),
        dict(session_kind="subagent", generated_title="Hidden child"),
        dict(generated_title="", session_summary="", num_messages=0),
        dict(generated_title="", session_summary="", num_messages=0, session_kind="fork"),
        dict(generated_title="Earlier activity", updated_at="2040-02-04T05:00:00Z",
             last_active_at="2000-02-04T05:00:00Z"),
    ]
    for index, fields in enumerate(rows, start=1):
        ident = str(uuid.UUID(int=index, version=4))
        folder = files[0].parents[1] / ident
        folder.mkdir()
        record = original | dict(info=dict(id=ident, cwd=str(work)), last_active_at="2001-01-01T12:16:00Z") | fields
        (folder / "summary.json").write_text(json.dumps(record), encoding="utf-8", newline="\n")
    return sid


def check(clients, log):
    with tempfile.TemporaryDirectory(prefix="Aster sessions 中 ") as tmp, \
            ThreadingHTTPServer(("127.0.0.1", 0), replay.Model) as model:
        root = Path(tmp).resolve()
        work = root / "工作 目录"
        work.mkdir()
        env = replay.test_environment(root, model.server_port)
        loopback = f"http://127.0.0.1:{model.server_port}"
        env.update(NO_PROXY="127.0.0.1", HTTPS_PROXY=loopback, HTTP_PROXY=loopback, ALL_PROXY=loopback)
        model.requests = []
        threading.Thread(target=model.serve_forever, args=(.02,), daemon=True).start()
        rows = []
        try:
            def compare(case, *args):
                result = {arm: invoke(path, ["sessions", *args], work, env) for arm, path in clients.items()}
                different = [key for key in result["A"] if result["A"][key] != result["B"][key]]
                row = dict(case=case, arguments=args, **result, differences=different)
                log.write(json.dumps(row, ensure_ascii=False) + "\n")
                log.flush()
                rows.append(row)
                print(case, different or "ok", flush=True)
                return result["A"]

            empty = compare("empty", "list")
            require(empty["status"] == 0 and empty["stdout"] == "No sessions found.\n", "wrong empty fixture")
            sid = populate(root, work, env, clients["A"])
            requests = len(model.requests)
            require(sum(r.get("stream") is True for r in model.requests) == 1, "expected one streamed prompt")
            sessions = root / ".aster" / "sessions"
            before = {p: sha(p) for p in sessions.glob("*/*/*") if p.is_file()}
            inventory = compare("grouped", "list")
            require(inventory["status"] == 0 and inventory["stdout"].count(sid) == 1
                    and "Label: Alpha" in inventory["stdout"] and "Label: Beta" in inventory["stdout"]
                    and "Hidden" not in inventory["stdout"] and "Visible fallback" in inventory["stdout"],
                    "wrong history fixture")
            for name, args in (
                ("zero", ["list", "--limit=0"]), ("first", ["list", "-n1"]),
                ("limit", ["list", "--limit", "2"]), ("json", ["list", "--json"]),
                ("missing-limit", ["list", "-n"]), ("invalid-limit", ["list", "--limit", "abc"]),
                ("negative-limit", ["list", "-n", "-1"]), ("missing-query", ["search"]),
                ("search-id", ["search", sid]), ("search-text", ["search", "needle"]),
                ("search-unicode", ["search", "你好"]), ("search-none", ["search", "absent"]),
                ("search-limited", ["search", "-n", "1", "Visible"]),
            ):
                result = compare(name, *args)
                if name.startswith("search-"):
                    require(result["status"] == 0 and "Total:" in result["stdout"], "baseline search failed")
                    if name in {"search-id", "search-text", "search-unicode"}:
                        require(sid in result["stdout"], "baseline omitted seeded row")
            require(before == {p: sha(p) for p in sessions.glob("*/*/*") if p.is_file()},
                    "session source files changed during queries")
            require(requests == len(model.requests), "unexpected model request during inventory")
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
    dump(args.out / "manifest.json", dict(schema="aster.k.tui-sessions.v1", arms=inputs,
         script=sha(Path(__file__)), fixture=sha(Path(replay.__file__)), comparison=__doc__, release_eligible=False))
    with (args.out / "trials.jsonl").open("x", encoding="utf-8", newline="\n") as log:
        rows = check(clients, log)
    require(inputs == {key: identity(client) for key, client in clients.items()}, "CLI pair changed")
    failed = [r["case"] for r in rows if r["differences"]]
    dump(args.out / "report.json", dict(manifest=sha(args.out / "manifest.json"),
         trials=sha(args.out / "trials.jsonl"), total=len(rows), passed=len(rows) - len(failed), failed=failed,
         equal_stdout_and_status=sum(not (set(r["differences"]) - {"stderr"}) for r in rows),
         same_pair=inputs["A"] == inputs["B"], release_eligible=False))
    if failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
