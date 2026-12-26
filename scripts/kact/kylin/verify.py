"""Install a K-only pair to a fresh prefix and exercise it with a loopback model."""
from http.server import ThreadingHTTPServer
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import threading

base = Path.cwd()
sys.path.insert(0, str(base / "src/scripts/kact"))
import cli_archive
import pair_runtime
import replay
from toolchain import sha


def check(condition, message):
    if not condition:
        raise ValueError(message)


def chat(cli, fmt):
    with tempfile.TemporaryDirectory(prefix="麒麟 项目 ") as tmp, \
            ThreadingHTTPServer(("127.0.0.1", 0), replay.Model) as model:
        folder = Path(tmp).resolve()
        env = replay.test_environment(folder, model.server_port)
        env.update(ASTER_HOME=str(folder / ".aster"), LANG="C.UTF-8", TERM="dumb",
                   ASTER_DISABLE_CODEX_ACCOUNT="1", ASTER_DISABLE_QUARK_ACCOUNT="1")
        model.requests = []
        threading.Thread(target=model.serve_forever, daemon=True).start()
        try:
            call = subprocess.run([cli, "-p", replay.QUESTION, "--output-format", fmt], cwd=folder,
                                  env=env, capture_output=True, timeout=120, stdin=subprocess.DEVNULL)
        finally:
            model.shutdown()
        streams = [r for r in model.requests if r.get("stream")]
        if fmt == "yaml":
            check(call.returncode == 2 and call.stderr and not call.stdout and not model.requests,
                  "Expected early rejection of an unsupported format")
            return dict(exit=2, requests=0)
        check(call.returncode == 0 and not call.stderr, f"{fmt} failed {call.stderr[:256]!r}")
        check(len(streams) == 1 and streams[0]["model"] == "gpt", "Unexpected model stream")
        check(any(m["role"] == "user" and replay.QUESTION in str(m["content"])
                  for m in streams[0]["messages"]), "Unexpected prompt")
        text = call.stdout.decode("utf-8")
        answer = "".join(replay.CHUNKS)
        if fmt == "plain":
            check(text == answer + "\n", "Plain answer mismatch")
        else:
            events = [json.loads(line) for line in text.splitlines()]
            end = events[-1]
            check(end["outcome"] == "completed" and end["usage"], "Missing result")
            if fmt == "streaming-json":
                check(end["type"] == "end" and end["stopReason"] == "end_turn" and
                      [e["data"] for e in events if e["type"] == "text"] == replay.CHUNKS, "Bad chunks")
            else:
                check([e["type"] for e in events] == ["system", "assistant", "result"] and
                      events[0]["cwd"] == str(folder) and end["result"] == answer and
                      end["stop_reason"] == "end_turn", "Message stream mismatch")
        return dict(exit=0, streams=1, answer=answer)


def verify():
    out = base / "results"
    candidate = base / "candidate"
    meta = json.loads((candidate / "pair.json").read_text())
    target, stamp, hashes = meta["target"], meta["build_id"], meta["binaries"]
    check(target == "linux-x64" and meta["release_eligible"] is False, "Expected Linux candidate")
    package = out / "aster-k-kylin-2503-x86_64.tar.gz"
    dest = base / "install/bin"
    dest.parent.mkdir()
    cli_archive.write(package, target, candidate / "bin", stamp, hashes)
    archive = cli_archive.inspect(package, target, stamp, hashes, extract_to=dest)
    runtime = pair_runtime.runtime(target, dest, stamp)
    check(runtime["runner"]["native"], "Expected a guest-native run")
    print("PASS installed", stamp, flush=True)
    acp = replay.probe(dest / "aster-acp", True, flags=("--deny-account-imports",))
    print("PASS K ACP replay", flush=True)
    trials = {}
    for fmt in ("plain", "streaming-json", "streaming-messages-json", "yaml"):
        trials[fmt] = chat(dest / "aster", fmt)
        print("PASS", fmt, flush=True)
    check(all(sha(dest / n) == pin for n, pin in hashes.items()), "Installed binaries changed")
    report = dict(archive=archive, runtime=runtime, acp=acp["contract"], cli=trials)
    (out / "checks.json").write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")


if __name__ == "__main__":
    verify()
