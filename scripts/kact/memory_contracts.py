"""Offline, isolated memory ownership, fault and ranking contracts for real ACP executables."""
import argparse
from contextlib import contextmanager
from itertools import product
import json
import math
import os
from pathlib import Path
import statistics
import subprocess
import tempfile
import time
import zlib

from candidate import dump
from session_contracts import Peer
from toolchain import sha


def fixture(builder, root, count):
    conf = root / "memory.acl"
    conf.write_text("memory_dir = " + json.dumps(str(root / "memory")) + "\nmemory {llm_extraction=false}\n")
    subprocess.run([builder, "put", root / "memory", str(count)], timeout=60, check=True)
    return root / "memory/durable_memory"


def document(index):
    return f"For project {index} use the recipe maple_{index}_syrup."


class Storage:
    def __init__(self, peer, session):
        self.peer = peer
        self.session = session

    def raw(self, request, **override):
        params = dict(workspace_root=str(self.peer.workspace), session_id=self.session, request=request)
        return self.peer.rpc("_aster/memory/manage", params | override)

    def __call__(self, operation, *, error=None, **opts):
        message = self.raw(dict(operation=operation, **opts))
        if isinstance(error, int):
            assert message.get("error", {}).get("code") == error, message
            return
        assert "result" in message, message
        result = message["result"]
        assert Path(result["workspace_root"]) == self.peer.workspace
        assert Path(result["memory_directory"]) == self.peer.root / "memory"
        outcome = result["outcome"]
        if error:
            assert outcome.get("Err", {}).get("code") == error, (error, outcome)
            return
        assert "Ok" in outcome and outcome["Ok"]["operation"] == operation, outcome
        return outcome["Ok"]

    def read(self, key):
        return self("read", id=key)["item"]


@contextmanager
def open_owner(binary, root):
    with Peer(binary, root, flags=["--config-overlay", root / "memory.acl"]) as peer:
        sid = peer.rpc("session/new", dict(cwd=str(peer.workspace), mcpServers=[]))["result"]["sessionId"]
        yield Storage(peer, sid)


def manifest(directory):
    value = json.loads((directory / "manifest.json").read_bytes())
    layer = directory / "segments" / f'snapshot-{value["generation"]:020d}.bin'
    assert zlib.crc32(layer.read_bytes()) == value["docs_checksum"]
    return value, layer


def check_swap(first, second, fixture_bin, root, rows):
    folder = fixture(fixture_bin, root, 80)
    expected = {f"record-{i}": document(i) for i in range(80)}
    version = {}
    for step, exe in enumerate((first, second, first, second)):
        with open_owner(exe, root) as owner:
            page = owner("list", query="")
            assert page["total"] == len(expected) and len(page["items"]) == 50
            second_page = owner("list", query="", cursor=page["next_cursor"])
            assert second_page.get("next_cursor") is None
            combined = page["items"] + second_page["items"]
            assert [x["id"] for x in combined] == sorted(expected)
            for item in combined:
                k = item["id"]
                assert item["content"] == expected[k] and item["tags"] == ["demo", "scope-" + k.split("-")[1]]
                assert item["memory_type"] == "procedural" and math.isclose(item["importance"], .7, abs_tol=1e-7)
                assert item["timestamp"] == "2026-10-24T00:00:00Z"
                assert len(item["revision"]) == 64 and version.setdefault(k, item["revision"]) == item["revision"]
            rows.append(dict(session=step, case="pagination_metadata_and_revisions", checked=len(combined)))
            if step:
                from_cursor = owner("list", query="", cursor=previous)
                assert from_cursor == second_page
                owner("list", query="", cursor=stale, error="conflict")
                owner("read", id=deleted, error="missing")
                rows.append(dict(session=step, case="handoff_cursor_and_deletion"))
            stale = page["next_cursor"]
            for ix in range(10):
                number = 10 * step + ix
                key = f"record-{number}"
                before = owner.read(key)
                new = f"项目 {number} 采用黄铜标记「远征-{number}」，见 recipe_{number} — Ω."
                old = version[key]
                saved = owner("update", id=key, revision=old, content=new)["item"]
                assert saved["content"] == new and saved["revision"] != old
                assert saved == before | dict(content=new, revision=saved["revision"])
                owner("update", id=key, revision=old, content="stale", error="conflict")
                assert owner.read(key) == saved
                version[key] = saved["revision"]
                expected[key] = new
                rows.append(dict(session=step, case="compare_exchange_and_stale", key=key))
                listing = owner("list", query=f"远征-{number}」", memory_type="procedural",
                                created_after="2026-10-23T23:59:59Z", created_before="2026-10-24T00:00:01Z")
                assert listing["items"] == [saved]
                assert owner("search", query=f"远征-{number}」", limit=3)["items"] == [saved]
                rows.append(dict(session=step, case="unicode_ranked_and_filtered", key=key))
            deleted = "record-" + str(79 - step)
            owner("delete", id=deleted, revision="0" * 64, error="conflict")
            assert owner("delete", id=deleted, revision=version.pop(deleted))["id"] == deleted
            del expected[deleted]
            owner("read", id=deleted, error="missing")
            owner("list", query="", cursor=stale, error="conflict")
            previous = owner("list", query="")["next_cursor"]
            owner("list", query="unrelated", cursor=previous, error="conflict")
            rows.append(dict(session=step, case="delete_and_cursor_invalidation", key=deleted))
            for request in [dict(operation="read", id=""), dict(operation="search", query="a", limit=13),
                            dict(operation="search", query="  ", limit=1), dict(operation="list", query="", unknown=True),
                            dict(operation="update", id="record-44", revision="short", content="d")]:
                assert owner.raw(request)["error"]["code"] == -32602
            for mismatch in (dict(workspace_root=str(root)), dict(session_id="unknown")):
                assert owner.raw(dict(operation="list", query=""), **mismatch)["error"]["code"] == -32002
            rows.append(dict(session=step, case="scope_and_validation"))
        m, layer = manifest(folder)
        assert m["revision"] == 80 + (step + 1) * 11
        rows.append(dict(session=step, case="checksum", generation=m["generation"], revision=m["revision"],
                         snapshot_bytes=layer.stat().st_size, format=layer.read_bytes()[1]))
    with open_owner(first, root) as owner:
        assert owner("list", query="", cursor=previous)["items"] == [owner.read(k) for k in sorted(expected)[50:]]
        owner("read", id=deleted, error="missing")
        rows.append(dict(session=4, case="final_reopen"))


def faults(candidate, baseline, builder, root):
    """Change bytes only in synthetic files. Keep the read-side process hot."""
    folder = fixture(builder, root, 7)
    m, start = manifest(folder)
    wal = folder / "wal" / f'wal-{m["wal_active_seq"]:020d}.bin'
    expected = document(3)
    rows = []
    with open_owner(candidate, root) as owner:
        def damaged(path, label, truncate=False):
            original, stamp = path.read_bytes(), path.stat()
            replacement = original[:-1]
            if not truncate:
                replacement += bytes([original[-1] ^ 1])
            try:
                path.write_bytes(replacement)
                os.utime(path, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
                owner("read", id="record-3", error="failed")
                owner("search", query="recipe", limit=1, error="failed")
                assert path.read_bytes() == replacement
            finally:
                path.write_bytes(original)
            assert owner.read("record-3")["content"] == expected
            rows.append(label)

        assert owner.read("record-3")["content"] == expected
        damaged(folder / "manifest.json", "changed_manifest")
        damaged(wal, "bad_wal_checksum")
        damaged(wal, "short_committed_wal", True)
        damaged(start, "bad_snapshot_checksum")
        with wal.open("ab") as handle:
            handle.write(b"A3VW\x05\x00tail")
        before = wal.read_bytes()
        assert owner.read("record-3")["content"] == expected
        assert wal.read_bytes() == before
        rows.append("ignore_uncommitted_tail_without_rewriting")
        wal.write_bytes(before[:m["wal_bytes_since_checkpoint"]])
        for version in range(4):
            prior = owner.read("record-3")
            expected = f"Replaced by version {version} of the notebook."
            owner("update", id="record-3", revision=prior["revision"], content=expected)
            assert owner.read("record-3")["content"] == expected
        m, tip = manifest(folder)
        assert tip.read_bytes()[:2] == b"\x98\x05"
        damaged(tip, "delta_checksum")
        parent = folder / "segments" / f'snapshot-{m["generation"]-1:020d}.bin'
        damaged(parent, "parent_checksum")
        damaged(parent, "short_parent", True)
        # External writers must supersede an already cached projection.
        prior = owner.read("record-3")
        with open_owner(baseline, root) as other:
            new = other("update", id="record-3", revision=prior["revision"], content="External writer committed.")["item"]
        assert owner.read("record-3")["revision"] == new["revision"]
        assert owner("search", query="external", limit=1)["items"][0]["id"] == "record-3"
        owner("delete", id="record-3", revision=prior["revision"], error="conflict")
        rows.append("revalidate_external_publication")
    return rows


def queries(n):
    # Explicitly synthetic retrieval probes. Several queries share each
    # record, so the raw row count is not the independent sample count.
    terms = ["maple_{i}_syrup", "recipe maple_{i}_syrup", "project {i}", "use {i}", "project {i} syrup",
             "MAPLE_{i}_SYRUP.", "{i}_syrup.", "{i}", "recipe {i} project", "project\t{i}\nrecipe"]
    for i, template in product(range(n), terms):
        yield template.format(i=i), f"record-{i}", 1 + (i + terms.index(template)) % 12


def rankings(binaries, fixture_bin, root, count, out):
    folder = fixture(fixture_bin, root, count)
    data = {}
    for arm, binary in binaries.items():
        results = []
        with open_owner(binary, root) as owner:
            for query, key, limit in queries(count):
                start = time.monotonic_ns()
                hits = owner("search", query=query, limit=limit)["items"]
                elapsed = time.monotonic_ns() - start
                ids = [row["id"] for row in hits]
                assert len(set(ids)) == len(ids) <= limit
                rank = ids.index(key) + 1 if key in ids else None
                results.append(dict(query=query, expected=key, limit=limit, ids=ids, rank=rank, ns=elapsed))
        manifest(folder)
        data[arm] = results
        dump(out / ("ranking-" + arm + ".json"), results)
        print(arm, "retrieved", sum(bool(r["rank"]) for r in results), "of", len(results), flush=True)
    metrics = {}
    for arm, results in data.items():
        times = sorted(r["ns"] for r in results)
        metrics[arm] = dict(queries=len(results), documents=count,
                            recall_at_requested_k=statistics.mean(bool(r["rank"]) for r in results),
                            mrr=statistics.mean(1 / r["rank"] if r["rank"] else 0 for r in results),
                            throughput_per_s=len(times) * 1e9 / sum(times),
                            **{f"p{p}_ms": times[math.ceil(len(times)*p/100)-1]/1e6
                               for p, minimum in [(50, 30), (95, 200), (99, 1000)] if len(times) >= minimum})
    same = [x["ids"] == y["ids"] for x, y in zip(data["A"], data["B"], strict=True)]
    print("identical ranking", sum(same), "of", len(same), flush=True)
    return dict(arms=metrics, identical=sum(same), queries=len(same), different=[i for i, v in enumerate(same) if not v])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--baseline", type=Path, required=True)
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--fixture", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--documents", choices=[0, 10, 100], type=int, default=100)
    parser.add_argument("--ranking-only", action="store_true")
    args = parser.parse_args()
    if not __debug__ or (args.ranking_only and not args.documents):
        parser.error("active assertions and at least one contract are required")
    arms = {"A": args.baseline.resolve(strict=True), "B": args.candidate.resolve(strict=True)}
    out = args.out
    out.mkdir(parents=True)
    fixture_bin = args.fixture.resolve(strict=True)
    hashes = {k: sha(v) for k, v in arms.items()}
    report = dict(schema="aster.k.memory-contracts.v1", source=sha(Path(__file__)), arms=hashes,
                  fixture=sha(fixture_bin), offline=True, swap={})
    if not args.ranking_only:
        with tempfile.TemporaryDirectory() as directory:
            report["candidate_faults"] = faults(arms["B"], arms["A"], fixture_bin, Path(directory).resolve())
            print("candidate faults", len(report["candidate_faults"]), "passed", flush=True)
        for first, second in product(arms, repeat=2):
            rows = []
            with tempfile.TemporaryDirectory() as directory:
                check_swap(arms[first], arms[second], fixture_bin, Path(directory).resolve(), rows)
            print(first+second, len(rows), "passed", flush=True)
            dump(out / (first + second + ".json"), rows)
            report["swap"][first + second] = len(rows)
    if args.documents:
        with tempfile.TemporaryDirectory() as directory:
            report["ranking"] = rankings(arms, fixture_bin, Path(directory).resolve(), args.documents, out)
    assert hashes == {k: sha(v) for k, v in arms.items()}
    dump(out / "report.json", report)
    if report.get("ranking", {}).get("different"):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
