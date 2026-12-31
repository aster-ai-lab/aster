"""Read-only ACP session catalog checks, against a synthetic corpus.

The expected rows are derived from the original inputs, never from the
other binary. Each arm gets a new tree with the same explicit timestamps.
"""
import argparse
import datetime as dt
from itertools import product
import json
import os
from pathlib import Path
import queue
import subprocess
import tempfile
import threading
import time

from candidate import dump
from toolchain import sha

CATALOG = "_aster/session/list"
KEY = "asterCode/sessionCatalog"
SCHEMA = "aster.code.session-catalog.v1"


class Peer:
    def __init__(self, binary, root, *, flags=(), journal=None, acl=None, user_layer=False):
        self.root = root
        self.workspace = root / "workspace"
        self.workspace.mkdir(exist_ok=True)
        self.env = {k: os.environ[k] for k in ("PATH", "SystemRoot", "WINDIR", "COMSPEC") if k in os.environ}
        home = root / "home"
        home.mkdir(exist_ok=True)
        self.env.update(HOME=str(home), USERPROFILE=str(home), ASTER_HOME=str(home / ".aster"),
                        ASTER_STATE_HOME=str(home / "state"), ASTER_LOG_FILE="0",
                        ASTER_DISABLE_GROK_ACCOUNT="1", ASTER_DISABLE_CURSOR_ACCOUNT="1",
                        ASTER_DISABLE_CODEX_ACCOUNT="1", LANG="en_US.UTF-8")
        if journal in ("wal", "truncate"):
            self.env["GROK_SQLITE_JOURNAL_MODE"] = journal
        config = home / ".aster/config.acl" if user_layer else root / "isolated.acl"
        config.parent.mkdir(parents=True, exist_ok=True)
        if acl is None:
            acl = ('default_model="unused/disabled"\nproviders "unused" {'
                   ' api_key="synthetic" base_url="http://127.0.0.1:9/v1" models "disabled" {} }\n')
        config.write_text(acl, encoding="utf-8")
        self.messages = queue.Queue(maxsize=1024)
        options = [] if user_layer else ["--config", config]
        self.proc = subprocess.Popen([binary, *options, "--cwd", self.workspace, *flags], cwd=self.workspace,
                                     env=self.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.DEVNULL, start_new_session=True)
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()
        self.request = 0

    def _read(self):
        try:
            for line in self.proc.stdout:
                self.messages.put(json.loads(line))
        finally:
            self.messages.put(None)

    def __enter__(self):
        try:
            result = self.rpc("initialize", dict(protocolVersion=1, clientCapabilities={}))
            assert "result" in result, result
            return self
        except BaseException:
            self.close()
            raise

    def close(self):
        self.proc.stdin.close()
        try:
            self.proc.wait(timeout=20)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
            raise
        finally:
            self.reader.join(timeout=3)
            self.proc.stdout.close()
        assert self.proc.returncode == 0, self.proc.returncode

    def __exit__(self, *_):
        self.close()

    def rpc(self, method, params, *, notifications=None):
        self.request += 1
        data = dict(jsonrpc="2.0", method=method, id=self.request, params=params)
        self.proc.stdin.write(json.dumps(data, ensure_ascii=False).encode("utf8") + b"\n")
        self.proc.stdin.flush()
        while True:
            response = self.messages.get(timeout=40)
            if response is None:
                raise EOFError(method)
            if "method" in response and "id" not in response:
                if notifications is not None:
                    notifications.append(response)
                continue
            assert response.get("id") == self.request, response.get("id")
            return response


def corpus(work, count=24):
    expected = []
    for i in range(count):
        key = f"item-{i:03d}"
        kind = [None, "interactive", "headless"][i % 3]
        first = f"工作组 {i % 5} • task {i}\n原文 {i % 4} " + ("终" * 1550 if i == 2 else "detail")
        if kind:
            folder = work / ".aster/sessions/2026-01-01" / key
            folder.mkdir(parents=True, exist_ok=True)
            metadata = dict(schema="aster.code.session-folder.v1", id=key, sessionKind=kind,
                            created_at="2026-01-01T00:00:00Z", workspace=str(work), effect_log=key + ".jsonl")
            (folder / "session.json").write_text(json.dumps(metadata))
        else:
            folder = work / ".aster/effect-log"
            folder.mkdir(parents=True, exist_ok=True)
        log = folder / (key + ".jsonl")
        fact = dict(type="user.message", key="user:1", seq=1, payload=dict(text=first))
        log.write_text(json.dumps(fact, ensure_ascii=False) + "\n", encoding="utf-8")
        stamp = 1767225600 + i
        os.utime(log, (stamp, stamp))
        summary = first.splitlines()[0]
        if kind and i % 4 == 0:
            summary = f"Published title {i}"
            (folder / "automatic-title.json").write_text(json.dumps(summary))
        row = dict(summary=summary, firstPrompt=first.encode("utf8")[:4096].decode("utf8", "ignore"),
                   firstPromptTruncated=len(first.encode("utf8")) > 4096, numMessages=1, factCount=1, id=key,
                   updatedAt=dt.datetime.fromtimestamp(stamp, dt.timezone.utc).isoformat().replace("+00:00", "Z"),
                   source="local", cwd=str(work), _meta={KEY: SCHEMA})
        if kind:
            row.update(sessionKind=kind, createdAt=metadata["created_at"])
        expected.append(row)
    return expected[::-1]


def cases(full):
    terms = ["", "item-00", "Published", "原文 2", "工作组 1", "task 1", "missing", "终终", "item-019", "detail"]
    for term, limit, mode, facets in product(terms if full else terms[:4], [1, 3, 7, 23, 100] if full else [3, 100],
                                             ["include", "only", "exclude"], [None, ["build", "chat"]]):
        req = dict(limit=limit, query=term, headless=mode)
        if facets is not None:
            req["_meta"] = {"aster/facetFilters": {"kind": facets}}
        yield req


def check_view(response, query, rows):
    result = response["result"]
    assert result["_meta"]["aster/listScope"] == "cwd"
    meta = result["_meta"][KEY]
    policy = query["headless"]
    facets = query.get("_meta", {}).get("aster/facetFilters", {}).get("kind")
    filtered = [r for r in rows if any(query["query"] in r[k] for k in ("id", "firstPrompt", "summary"))]
    truncated = len(filtered) > query["limit"]
    filtered = filtered[:query["limit"]]
    unknown = 0
    if policy != "include":
        unknown = sum("sessionKind" not in row for row in filtered)
        desired = "headless" if policy == "only" else "interactive"
        filtered = [r for r in filtered if r.get("sessionKind") == desired]
    assert meta == dict(schema=SCHEMA, skippedEntries=0, unclassifiedPageEntries=unknown, truncated=truncated,
                        incomplete=bool(unknown or (truncated and policy != "include")), headlessPolicy=policy,
                        kindFacets=facets), "metadata"
    actual = result["sessions"]
    assert [x["id"] for x in actual] == [x["id"] for x in filtered], "selection"
    for a, b in zip(actual, filtered):
        assert ("sessionKind" in a) == ("sessionKind" in b), "guessed_kind"
        for k, v in b.items():
            assert a[k] == v, k


def run(binary, full):
    results = []
    with tempfile.TemporaryDirectory(prefix="catalog-") as temp:
        root = Path(temp).resolve()
        with Peer(binary, root) as engine:
            work = engine.workspace

            def test(key, req, fn):
                start = time.monotonic_ns()
                packet = engine.rpc(CATALOG, req)
                row = dict(name=key, ms=round((time.monotonic_ns() - start) / 1e6, 4), ok=False)
                try:
                    assert fn(packet) is not False
                except (AssertionError, KeyError, TypeError, ValueError) as err:
                    row.update(error=str(err)[:96] or type(err).__name__, rpc_code=packet.get("error", {}).get("code"))
                else:
                    row["ok"] = True
                results.append(row)

            test("empty", {}, lambda p: not p["result"]["sessions"] and not (work / ".aster").exists())
            for i, req in enumerate([dict(limit=0), dict(limit=101), dict(limit=-1), dict(allowRelax="yes"), dict(other=1),
                                     dict(headless="guess"), dict(_meta={"aster/facetFilters": {"kind": ["x"]}}),
                                     dict(_meta={"other": 1}), dict(query="a"*4097)]):
                test(f"invalid-{i}", req, lambda p: p["error"]["code"] == -32602)
            for i, loc in enumerate([root, root / "absent"]):
                test(f"outside-{i}", dict(cwd=str(loc), allowRelax=True), lambda p: p["error"]["code"] == -32002)
            rows = corpus(work)
            for i, req in enumerate(cases(full)):
                test(f"query-{i}", req, lambda p: check_view(p, req, rows))
            bad = work / ".aster/effect-log/broken.jsonl"
            bad.write_bytes(b"invalid\n")
            test("invalid-log", {}, lambda p: p["result"]["_meta"][KEY]["incomplete"] and
                 p["result"]["_meta"][KEY]["skippedEntries"] == 1 and len(p["result"]["sessions"]) == len(rows))
            test("chat-only", {"_meta": {"aster/facetFilters": {"kind": ["chat"]}}},
                 lambda p: not p["result"]["sessions"] and not p["result"]["_meta"][KEY]["incomplete"])
            original = work / ".aster/sessions/2026-01-01/item-001"
            duplicate = work / ".aster/sessions/2026-01-02/item-001"
            duplicate.mkdir(parents=True)
            (duplicate / "session.json").write_bytes((original / "session.json").read_bytes())
            (duplicate / "item-001.jsonl").write_bytes((original / "item-001.jsonl").read_bytes())
            test("ambiguous", {}, lambda p: p["result"]["_meta"][KEY]["skippedEntries"] == 3 and
                 "item-001" not in [x["id"] for x in p["result"]["sessions"]])
            assert bad.read_bytes() == b"invalid\n"
    return results


if __name__ == "__main__":
    cli = argparse.ArgumentParser()
    cli.add_argument("--arm", nargs=2, action="append", required=True)
    cli.add_argument("--out", type=Path, required=True)
    cli.add_argument("--full", action="store_true")
    args = cli.parse_args()
    args.out.mkdir(parents=True)
    failed = 0
    for arm, path in args.arm:
        executable = Path(path).resolve(strict=True)
        observed = run(executable, args.full)
        failures = [x for x in observed if not x["ok"]]
        print(arm, "failed", len(failures), "of", len(observed), failures[:2], flush=True)
        failed += len(failures)
        dump(args.out / (arm + ".json"), dict(binary_sha256=sha(executable), source_sha256=sha(Path(__file__)),
                                              full=args.full, results=observed))
    raise SystemExit(int(failed != 0))
