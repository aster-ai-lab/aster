"""Exercise real ACP pipes with exact frame lengths and isolated, synthetic inputs."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile
import time

from candidate import dump
from paired_report import distribution
from session_contracts import Peer
from toolchain import sha
from wire_contracts import ACL, check, receive, write

SIZES = (128, 512, 4096, 16383, 16384, 16385, 65536, 1048576)
REPEATS = 32


def encode(key, length):
    head = json.dumps(dict(jsonrpc="2.0", method="_aster/health", params={}, id=key),
                      separators=(",",":")).encode()[:-1] + b',"padding":"'
    tail = b'"}\n'
    if length < len(head)+len(tail):
        raise ValueError("short frame")
    return head + b"x" * (length-len(head)-len(tail)) + tail


def validate(rows, keys):
    remaining = set(keys)
    for row in rows:
        key = row.get("id")
        if type(key) is not int or key not in remaining or check(row, key, {"ok":True}):
            raise ValueError("bad response or correlation")
        remaining.remove(key)
    if remaining:
        raise ValueError("missing response")


def eof_result(messages):
    row = messages.get(timeout=10)
    if row is None:
        return "dropped"
    validate([row], [999])
    if messages.get(timeout=10) is not None:
        raise ValueError("unexpected trailing message")
    return "answered"


def exercise(path, sizes):
    raw = {}
    with tempfile.TemporaryDirectory() as tmp, Peer(path, Path(tmp), acl=ACL) as peer:
        keys = range(2, 259)
        write(peer, b"".join(encode(k,128) for k in keys), False)
        validate([receive(peer) for _ in keys], keys)
        for n in sizes:
            raw[n] = []
            for i in range(REPEATS):
                frame = encode(300+i,n)
                start = time.monotonic_ns()
                write(peer,frame,False)
                row = receive(peer)
                elapsed = time.monotonic_ns()-start
                validate([row],[300+i])
                raw[n].append(elapsed)
        write(peer, encode(999,16385)[:-1], False)
        peer.proc.stdin.close()
        return raw, eof_result(peer.messages)


def check_limit(binary):
    # K's explicit bound includes the line terminator. Fill the frame without
    # LF, then exceed the bound with LF. No JSON dispatch should occur.
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        config = root/"offline.acl"
        config.write_text(ACL)
        env = dict(HOME=tmp, USERPROFILE=tmp, ASTER_HOME=str(root/"home"),
                   ASTER_STATE_HOME=str(root/"state"), ASTER_LOG_FILE="0")
        proc = subprocess.run([binary,"--config",config,"--cwd",root],cwd=root,env=env,
                              input=b" "*(64*1024*1024)+b"\n",capture_output=True,timeout=45)
        if proc.returncode != 2 or proc.stdout or b"ACP frame exceeds 64 MiB" not in proc.stderr:
            raise ValueError("oversize not rejected")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for field in ["baseline","candidate","out"]:
        parser.add_argument("--"+field,required=True,type=Path)
    args = parser.parse_args()
    paths = dict(A=args.baseline.resolve(strict=True), B=args.candidate.resolve(strict=True))
    pins = {a:sha(p) for a,p in paths.items()}
    if pins["A"] == pins["B"]:
        raise ValueError("same binary")
    args.out.mkdir(parents=True)
    raw = []
    for order in ("AB","BA","BA","AB"):
        rows = {a:exercise(paths[a],SIZES if len(raw)%2==0 else SIZES[::-1]) for a in order}
        raw.append(dict(order=order,ns={a:r[0] for a,r in rows.items()},
                        eof={a:r[1] for a,r in rows.items()}))
    dump(args.out/"times.json",raw)
    check_limit(paths["B"])
    if pins != {a:sha(p) for a,p in paths.items()}:
        raise ValueError("inputs changed")
    missing = [a for a in paths if any(r["eof"][a] != "answered" for r in raw)]
    metrics = {n:{a:distribution(ns/1e6 for r in raw for ns in r["ns"][a][n]) for a in paths} for n in SIZES}
    dump(args.out/"report.json",dict(schema="aster.k.frame-benchmark.v1",live=False,release_eligible=False,
        arms=pins, runner=sha(Path(__file__)), times=sha(args.out/"times.json"), candidate_limit_verified=True,
        burst_frames_per_round=257, eof_frame_bytes=16384, eof_failed_arms=missing, latency_ms=metrics))
    if missing:
        raise ValueError(f"missing response to last unterminated frame on {missing}")


if __name__ == "__main__":
    main()
