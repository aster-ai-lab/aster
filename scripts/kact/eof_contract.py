"""Check real ACP shutdown behavior and durable effects in disposable workspaces."""
import argparse
import json
from pathlib import Path
import tempfile

from candidate import dump
from session_contracts import Peer
from toolchain import sha
from wire_contracts import ACL, SECRET, write


def trial(binary, valid, lf):
    with tempfile.TemporaryDirectory() as tmp:
        with Peer(binary, Path(tmp), acl=ACL) as peer:
            params = dict(cwd=str(peer.workspace), mcpServers=[] if valid else 5)
            request = dict(id=999, method="session/new", params=params, jsonrpc="2.0")
            write(peer, json.dumps(request).encode() + (b"\n" if lf else b""), False)
            if not lf:
                peer.proc.stdin.close()
            replies = []
            while (row := peer.messages.get(timeout=20)) is not None:
                if SECRET in json.dumps(row) or row.get("jsonrpc") != "2.0":
                    raise ValueError("invalid or sensitive output")
                if "method" in row and "id" not in row:
                    continue
                if row.get("id") != 999 or ("error" in row) == ("result" in row):
                    raise ValueError("bad correlation or response")
                if "error" in row:
                    replies.append(row["error"]["code"])
                else:
                    if not row["result"].get("sessionId"):
                        raise ValueError("missing session")
                    replies.append("created")
                peer.proc.stdin.close()
        files = len(list(peer.workspace.rglob("session.json")))
        expected = (["created"] if lf else []) if valid else [-32602]
        return dict(valid=valid, lf=lf, replies=replies, files=files,
                    ok=replies == expected and files == int(valid and lf))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("baseline", "candidate", "out"):
        parser.add_argument("--"+key, required=True, type=Path)
    args = parser.parse_args()
    paths = dict(A=args.baseline.resolve(strict=True), B=args.candidate.resolve(strict=True))
    pins = {a:sha(p) for a,p in paths.items()}
    if pins["A"] == pins["B"]:
        raise ValueError("identical binaries")
    args.out.mkdir(parents=True)
    rows = []
    for run, order in enumerate(("AB","BA","BA","AB")):
        for valid in (True, False):
            for lf in (True, False):
                for arm in order:
                    rows.append(dict(run=run, arm=arm, **trial(paths[arm], valid, lf)))
    if pins != {a:sha(p) for a,p in paths.items()}:
        raise ValueError("inputs changed")
    passed = {a:sum(r["ok"] for r in rows if r["arm"] == a) for a in paths}
    dump(args.out/"report.json",dict(arms=pins, runner=sha(Path(__file__)), passed=passed,
         schema="aster.k.eof-contract.v1", live=False, release_eligible=False, rows=rows))
    print(passed)
    if not all(r["ok"] for r in rows):
        raise ValueError("unexpected EOF effect or response")


if __name__ == "__main__":
    main()
