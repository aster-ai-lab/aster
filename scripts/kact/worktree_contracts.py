"""Exercise both directions of SQLite worktree handoff in fresh homes."""
import argparse
from collections import Counter
import shutil
import subprocess
from contextlib import closing
import itertools
import json
import os
from pathlib import Path
import re
import socket
import sqlite3
import tempfile
import time

from candidate import dump
from session_contracts import Peer
from toolchain import sha

PREFIX = "_aster/git/worktree/"
KINDS = ("manual", "session", "fork", "pool", "ab", "subagent")


def report(**counts):
    empty = dict.fromkeys(("dead_removed expired_removed skipped_alive never_expiring kept_unsafe no_repo_paths "
                           "not_judged unnamed names_collected remove_failed pin_gc_examined pin_gc_pruned "
                           "pin_gc_deferred pin_gc_kept").split(), 0)
    empty.update(kept=[], kept_reasons={})
    return empty | counts


def rpc(peer, name, params, expect=None):
    response = peer.rpc(PREFIX + name, params)
    if expect:
        assert "result" not in response and response["error"]["code"] == expect, (name, response)
        return response["error"].get("data", "")
    assert "error" not in response and response["result"].get("error", True) is None, (name, response)
    return response["result"]["result"]


def database(home, mode):
    tag = re.sub(r"[^a-z0-9]", "-", socket.gethostname().strip().lower())[:24].strip("-")
    suffix = f".h-{tag}" if mode == "truncate" and tag else ""
    return home / f"worktrees{suffix}.db"


def insert(db, record):
    with closing(sqlite3.connect(db)) as conn, conn:
        conn.execute("INSERT INTO worktrees VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                     [record[k] if k != "metadata" else json.dumps(record[k]) for k in record])


def record(path, index, **options):
    return dict(id=f"id-{index}", path=str(path), source_repo="unknown", repo_name="alpha",
                kind=KINDS[index % len(KINDS)], creation_mode="linked", git_ref=None,
                head_commit=None, session_id=None, creator_pid=None, created_at=index+1,
                last_accessed_at=None, status="alive", metadata={"label": f"松-{index}"}) | options


def check(writer, reader, root, mode, rows):
    db = database(root / "home/.aster", mode)
    with Peer(writer, root, journal=mode) as first:
        assert rpc(first, "db/path", {"ignored": 1}) == {"path": str(db)}
        assert rpc(first, "list", {}) == [] and not db.exists()
        for method in ("create_from_worktree_sync", "resume_session"):
            reason = rpc(first, method, {}, -32601)
            assert "system Git" in reason and "aster --cwd <path>" in reason
        for invalid in ({"unknown": False}, {"repo": 0}, {"type": ["invalid"]}, {"type": "ab"},
                        {"type": ["session", "manual"]}, {"type": [None]}, {"includeAll": "true"}):
            rpc(first, "list", invalid, -32602)
        for bad in ("", "bad", "-1d", "7x", "3D", "9223372036854775808s", "106751991167301d", "1.5h", 1):
            rpc(first, "gc", {"maxAge": bad}, -32602)
        for bad in ({"force": 1}, {"dryRun": None}, {"mode": "fast"}):
            rpc(first, "gc", bad, -32602)
        assert not db.exists()
        rows.append("uncreated_and_errors")
        for age in (" 7d ", "30m", "0s", "24h", "9223372036854775807s", None):
            assert rpc(first, "gc", dict(maxAge=age, dryRun=True)) == report()
        assert db.is_file()
        with closing(sqlite3.connect(db)) as conn:
            assert conn.execute("select value from meta where key='schema_version'").fetchone() == ("1",)
            assert conn.execute("pragma integrity_check").fetchall() == [("ok",)]
        rows.append("empty_database")
    # Neither arm supplies the expected records. Use plain SQLite to seed exact
    # values, including empty/missing fields and punctuation in bound filters.
    records = []
    for i in range(12):
        path = root / f"w {i}"
        if i != 4:
            path.mkdir()
        rec = record(path, i, repo_name="alpha" if i % 2 else "we're 松", status="dead" if i in (0, 9) else "alive",
                     git_ref="refs/heads/main" if i % 2 else None, session_id=f"session-{i}" if i % 3 else None,
                     last_accessed_at=int(time.time()) + 86400, creator_pid=None if i % 3 else os.getpid())
        insert(db, rec)
        records.insert(0, rec)
    with Peer(reader, root, journal=mode) as second:
        for repo, kind, all_rows in itertools.product((None, "alpha", "we're 松", "' OR 1=1 --", ""),
                                                      (None, *KINDS), (False, True)):
            query = dict(repo=repo, type=[f" {kind.upper()} "] if kind else [], includeAll=all_rows)
            expected = [r for r in records if (all_rows or r["status"] == "alive") and
                        (repo is None or r["repo_name"] == repo) and (not kind or kind == r["kind"])]
            actual = rpc(second, "list", query)
            assert actual == expected, (query, actual, expected)
            rows.append(f"list_{repo}_{kind}_{all_rows}")
        assert rpc(second, "gc", dict(dryRun=True)) == report(dead_removed=3)
        assert rpc(second, "list", {"includeAll": True}) == records
        rows.append("dry_run")
        assert rpc(second, "gc", {}) == report(dead_removed=3)
        expected = [r for r in records if r["status"] == "alive" and Path(r["path"]).exists()]
        assert rpc(second, "list", {"includeAll": True}) == expected
        assert all((root / f"w {i}").is_dir() for i in (0, 9))
        rows.append("dead_registry_entries_only")
    protected = root / "untracked"
    protected.mkdir()
    marker = protected / "file"
    marker.write_bytes(b"must survive")
    empty = root / "empty"
    empty.mkdir()
    active = root / "active"
    active.mkdir()
    for row in (record(protected, 101), record(empty, 102), record(active, 103, creator_pid=os.getpid())):
        insert(db, row)
    with Peer(writer, root, journal=mode) as final:
        kept = dict(kept_unsafe=1, kept=[dict(path=str(protected), reason="no-repo")], kept_reasons={"no-repo": 1})
        age = dict(maxAge="1h", dryRun=True)
        if os.name != "nt":
            verdict = rpc(final, "gc", age)
            assert verdict == report(no_repo_paths=1, skipped_alive=1, **kept), verdict
            assert active.is_dir()
            rows.append("live_process")
        verdict = rpc(final, "gc", age | {"force": True})
        assert verdict == report(no_repo_paths=2, **kept), verdict
        assert active.is_dir() and empty.is_dir() and marker.read_bytes() == b"must survive"
        rows.append("force_still_checks_content")
        verdict = rpc(final, "gc", dict(maxAge="1h", force=True))
        assert verdict == report(no_repo_paths=2, **kept), verdict
        assert not empty.exists() and not active.exists() and marker.read_bytes() == b"must survive"
        rows.append("age_pass")
    with closing(sqlite3.connect(db)) as conn:
        assert conn.execute("pragma integrity_check").fetchall() == [("ok",)]
    db.write_bytes(b"broken registry")
    with Peer(reader, root, journal=mode) as again:
        rpc(again, "list", {}, -32603)
        assert db.read_bytes() == b"broken registry"
    rows.append("corrupt_read_only")


def git(where, *args):
    env = dict(PATH=os.environ["PATH"], HOME=str(where.parent), GIT_CONFIG_NOSYSTEM="1", LANG="C")
    if os.name == "nt":
        env.update(USERPROFILE=env["HOME"], SYSTEMROOT=os.environ["SYSTEMROOT"])
    return subprocess.check_output(
        ["git", "-c", "user.name=test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgSign=false",
         "-c", "core.hooksPath=" + os.devnull, *args], cwd=where, env=env, stderr=subprocess.STDOUT, timeout=30
    ).decode().strip()


def check_linked(writer, reader, root, rows):
    db = database(root / "home/.aster", "wal")
    src = root / "src"
    src.mkdir()
    git(src, "init", "-q")
    (src / "tracked").write_bytes(b"file\n")
    (src / ".gitignore").write_bytes(b"ignored\n")
    git(src, "add", ".")
    git(src, "commit", "-m", "first")
    with Peer(writer, root, journal="wal") as create:
        assert rpc(create, "gc", {}) == report()
    removable = ("copy", "clean", "branch", "reflog", "old", "recent")
    keep = dict(dirty="dirty", hidden="hidden-from-status", ignored="ignored-content: ignored", untracked="dirty",
                detached="unpushed", local="worktree-local-state: custom", embedded="embedded-repo: embedded",
                locked="worktree-local-state: locked")
    recover = {}
    for i, key in enumerate((*removable, *keep)):
        dest = root / key
        if key == "copy":
            shutil.copytree(src, dest)
        else:
            git(src, "worktree", "add", "--detach", str(dest))
        if key == "hidden":
            git(dest, "update-index", "--assume-unchanged", "tracked")
        if key in ("hidden", "dirty"):
            (dest / "tracked").write_bytes(b"changed")
        if key in ("ignored", "untracked"):
            (dest / key).write_bytes(b"survives")
        if key in ("branch", "detached", "reflog", "old", "recent"):
            if key == "branch":
                git(dest, "switch", "-c", "local")
            git(dest, "commit", "--allow-empty", "-m", key)
            recover[key] = git(dest, "rev-parse", "HEAD")
            if key in ("reflog", "old", "recent"):
                git(dest, "reset", "--hard", "HEAD^")
            if key in ("old", "recent"):
                stamp = 1 if key == "old" else int(time.time())
                git(dest, "update-ref", f"refs/grok/reclaimed/{key}/{stamp}/{recover[key]}", recover[key])
        if key == "embedded":
            git(dest, "init", "embedded")
        if key == "local":
            local = Path(git(dest, "rev-parse", "--absolute-git-dir")) / "custom"
            local.write_bytes(b"survives")
        if key == "locked":
            git(src, "worktree", "lock", str(dest))
        insert(db, record(dest, i, source_repo=str(src)))
    kept = [dict(path=str(root / k), reason=v) for k, v in keep.items()]
    reasons = dict(Counter(v.partition(":")[0] for v in keep.values()))
    for preview, arm in ((True, writer), (False, reader)):
        with Peer(arm, root, journal="wal") as peer:
            observed = rpc(peer, "gc", dict(maxAge="2d", dryRun=preview, force=True))
            expected = report(expired_removed=len(removable), kept_unsafe=len(keep), kept=kept,
                              kept_reasons=reasons, names_collected=int(not preview))
            assert observed == expected, (observed, expected)
            records = rpc(peer, "list", dict(includeAll=True))
            expected_dirs = set(keep) | (set(removable) if preview else set())
            assert {Path(r["path"]).name for r in records} == expected_dirs
            assert {key for key in (*keep, *removable) if (root / key).is_dir()} == expected_dirs
            assert local.read_bytes() == b"survives"
            assert (root / "hidden/tracked").read_bytes() == b"changed"
            assert (root / "ignored/ignored").read_bytes() == b"survives"
            assert (root / "untracked/untracked").read_bytes() == b"survives"
            assert git(src, "rev-parse", "local") == recover["branch"]
            assert git(root / "detached", "rev-parse", "HEAD") == recover["detached"]
            rows.append("preview" if preview else "commit")
    refs = git(src, "for-each-ref", "--format=%(objectname)", "refs/grok/reclaimed/").splitlines()
    assert sorted(refs) == sorted([recover["reflog"], recover["recent"]]), refs
    assert not list(root.glob("*.deleted-*"))
    rows.append("recoverable_reflog_and_expiry")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--arm", nargs=2, action="append", required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--linked", action="store_true", help="also construct linked Git worktrees and verify every retained file")
    args = parser.parse_args()
    if not __debug__:
        raise SystemExit("Assertions required")
    arms = {label: Path(path).resolve(strict=True) for label, path in args.arm}
    args.out.mkdir(parents=True)
    hashes = {label: sha(path) for label, path in arms.items()}
    for a, b, mode in itertools.product(arms, arms, ("wal", "truncate")):
        rows = []
        with tempfile.TemporaryDirectory() as directory:
            check(arms[a], arms[b], Path(directory).resolve(), mode, rows)
        if args.linked and mode == "wal":
            with tempfile.TemporaryDirectory() as directory:
                check_linked(arms[a], arms[b], Path(directory).resolve(), rows)
        assert hashes == {label: sha(path) for label, path in arms.items()}
        dump(args.out / f"{a}{b}-{mode}.json", dict(sha256=hashes, first=a, second=b, journal=mode, passed=rows))
        print(a, b, mode, len(rows))


if __name__ == "__main__":
    main()
