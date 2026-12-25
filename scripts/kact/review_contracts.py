"""Session-scoped review admission and lifecycle, cross-runtime reopen tests."""
import argparse
import hashlib
import json
from pathlib import Path
import tempfile
import time

from candidate import dump
from session_contracts import Peer
from goal_contracts import STATE, expect, ok
from toolchain import sha

TARGET = "_aster/review/target"
ADMIT = "_aster/review/admit"
SETTLE = "_aster/review/settle"


def digest(domain, data):
    return "sha256:" + hashlib.sha256(domain.encode() + b"\x00" + data).hexdigest()


def target(root, paths):
    entries = [(name, digest("aster.code.review-target-file.v1", (root / name).read_bytes()))
               for name in sorted(paths)]
    return digest("aster.code.review-target.v1", json.dumps(entries, ensure_ascii=False, separators=(",", ":")).encode())


def bind(sid, policy, paths, fingerprint):
    def draft(key):
        return dict(findingId=key, category="correctness", severity="warning",
                    claim="The total needs a unit.", evidence="data/info.txt:1",
                    quote="total", suggestion="Name the unit.",
                    subject=dict(type="opaque", kind="engineering.target", uri=fingerprint))
    return dict(sessionId=sid, scenarioId="engineering.change", sourceReviewId="review-alpha", workPolicyDigest=policy,
                target=dict(paths=paths, digest=fingerprint), scope=dict(type="sessionTarget"),
                findings=[draft(key) for key in ("one", "two")])


def action(binding, finding, kind, **kwargs):
    return dict(sessionId=binding["sessionId"], scope=binding["scope"], targetDigest=binding["target"]["digest"],
                findingId=finding, action=dict(type=kind, **kwargs))


def snapshot(work):
    path, = (work.parent / "home/.aster/session-store/v1/sessions").glob("id_*.json")
    return path


def statuses(work):
    stored = json.loads(snapshot(work).read_text())["session_review"]
    return {row["findingId"]: row["status"] for row in stored["findings"]}


def check(writer, reader, root, rows):
    def record(name, func):
        item = dict(name=name, ok=False)
        rows.append(item)
        at = time.monotonic_ns()
        try:
            value = func()
            item["ok"] = True
            return value
        except Exception as exc:
            item["failure"] = str(exc)[:120]
            raise
        finally:
            item["elapsed_ns"] = time.monotonic_ns() - at

    def reject(method, params):
        before = snapshot(work).read_bytes()
        expect("error" in peer.rpc(method, params), "invalid command accepted")
        expect(snapshot(work).read_bytes() == before, "rejected command changed snapshot")

    def move(command, status):
        expect(ok(peer, SETTLE, command) == {"status": status}, "wrong settlement")
        expect(statuses(work)[command["findingId"]] == status, "status not persisted")

    with Peer(writer, root) as peer:
        work = peer.workspace
        sid = ok(peer, "session/new", dict(cwd=str(work), mcpServers=[]))["sessionId"]
        cfg = dict(cwd=str(work), sessionId=sid, mcpServers=[])
        (work / "data").mkdir()
        paths = ["账本.bin", "data/info.txt"]
        (work / paths[0]).write_bytes(b"\0\xff\n")
        file = work / paths[1]
        file.write_text("total=5\n")
        def pin(entries):
            return ok(peer, TARGET, dict(sessionId=sid, paths=entries))["digest"]
        correct = target(work, paths)
        record("target", lambda: expect(pin(paths) == correct, "target digest"))
        record("canonical_order", lambda: expect(pin(paths[::-1]) == correct, "sort order"))
        for key, bad in (("repeat", [paths[0], paths[0]]), ("absent", ["missing"]),
                         ("empty", []), ("traversal", ["../isolated.acl"]), ("absolute", [str(file)]),
                         ("directory", ["data"]), ("limit", [f"p-{i}" for i in range(257)])):
            record(key, lambda: reject(TARGET, dict(sessionId=sid, paths=bad)))
        if hasattr(Path, "symlink_to"):
            (work / "link").symlink_to(root / "isolated.acl")
            record("escape", lambda: reject(TARGET, dict(sessionId=sid, paths=["link"])))
        policy = ok(peer, STATE, dict(session_id=sid))["work_policy_digest"]
        command = bind(sid, policy, paths, correct)
        first, second = command["findings"]
        for key, change in (("no_findings", dict(findings=[])), ("unknown_scenario", dict(scenarioId="unspecified")),
                            ("wrong_policy", dict(workPolicyDigest="sha256:" + "0"*64)),
                            ("bad_target", dict(findings=[dict(first, subject=dict(first["subject"], uri="other"))])),
                            ("stale_step", dict(scope=dict(type="goalStep", goalId="none", goalRevision=1,
                                                           planRevision=1, stepId="step", runId="run"))),
                            ("invalid_second", dict(findings=[first, dict(second, evidence="")])),
                            ("oversized", dict(findings=[dict(first, claim="1"*16385)]))):
            record(key, lambda: reject(ADMIT, dict(command, **change)))
        file.write_text("total=6\n")
        record("target_changed", lambda: reject(ADMIT, command))
        file.write_text("total=5\n")
        record("admit", lambda: expect(ok(peer, ADMIT, command) == {"admitted": 2}, "not admitted"))
        record("snapshot", lambda: expect(statuses(work) == dict(one="pending", two="pending"), "wrong pending"))
        record("accept_without_address", lambda: reject(SETTLE, action(command, "one", "accept", reviewId="r")))
        record("missing_finding", lambda: reject(SETTLE, action(command, "three", "waive")))
    with Peer(reader, root) as peer:
        record("cross_load", lambda: ok(peer, "session/load", cfg))
        address = action(command, "one", "address", runId="run-response")
        record("wrong_subject", lambda: reject(SETTLE, dict(address, targetDigest="stale")))
        record("address", lambda: move(address, "addressed"))
        record("double_address", lambda: reject(SETTLE, address))
        record("waive_addressed", lambda: reject(SETTLE, action(command, "one", "waive")))
        record("waive_pending", lambda: move(action(command, "two", "waive"), "waived"))
    with Peer(writer, root) as peer:
        record("return_load", lambda: ok(peer, "session/load", cfg))
        record("accept", lambda: move(action(command, "one", "accept", reviewId="approved"), "accepted"))
        record("terminal", lambda: reject(SETTLE, address))
        record("final", lambda: expect(statuses(work) == dict(one="accepted", two="waived"), "terminal mismatch"))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--arm", nargs=2, action="append", required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    args.out.mkdir(parents=True)
    failures = 0
    for a, first in args.arm:
        for b, second in args.arm:
            rows = []
            writer, reader = (Path(value).resolve(strict=True) for value in (first, second))
            with tempfile.TemporaryDirectory() as tmp:
                try:
                    check(writer, reader, Path(tmp).resolve(), rows)
                except Exception as exc:
                    if not rows or rows[-1]["ok"]:
                        rows.append(dict(name="harness", ok=False, failure=type(exc).__name__))
            bad = [r for r in rows if not r["ok"]]
            dump(args.out / f"{a}-{b}.json", dict(writer=sha(writer), reader=sha(reader), suite=sha(Path(__file__)), results=rows))
            print(a, b, len(rows), "failed", len(bad), bad[:1])
            failures += len(bad)
    raise SystemExit(int(bool(failures)))


if __name__ == "__main__":
    main()
