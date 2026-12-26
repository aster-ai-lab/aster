"""Exercise the compiled K smoke harness next to a real K ACP, using only loopback providers."""
from http.server import ThreadingHTTPServer
from pathlib import Path
import argparse
import subprocess
import sys
import tempfile
import threading

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "scripts/kact"))
from replay import CHUNKS, QUESTION, Model, test_environment
from tool_contracts import Playback, Spec


def check(harness, mode):
    with tempfile.TemporaryDirectory(prefix="ACP 测试 ") as scratch, \
            ThreadingHTTPServer(("127.0.0.1", 0), Model if mode in ("text", "resume") else Playback) as model:
        directory = Path(scratch).resolve()
        (directory / "sample").mkdir()
        env = test_environment(directory, model.server_port)
        agent = harness.with_name("aster-acp" + harness.suffix)
        identity = subprocess.check_output([agent, "--build-id"], cwd=directory, env=env,
                                           timeout=10, text=True, encoding="utf-8").strip()
        model.requests = []
        model.active = Spec("check", "write", dict(file_path="sample/file.txt", content="test"))
        model.sent, model.outputs, model.available, model.debug = 0, [], False, False
        threading.Thread(target=model.serve_forever, daemon=True).start()
        try:
            expected = {"text": "".join(CHUNKS), "resume": "".join(CHUNKS),
                        "reject-once": "denied", "interrupt": ""}.get(mode, "RECORDED")
            subprocess.run([harness, identity, QUESTION, expected, mode], cwd=directory,
                           env=env, timeout=50, check=True)
        finally:
            model.shutdown()
        files = {file.name: file.read_bytes() for file in (directory / "sample").iterdir()}
        if files != ({"file.txt": b"test"} if mode == "allow-once" else {}):
            raise ValueError(f"Unexpected file effects in {mode}")
        if mode in ("text", "resume"):
            streams = [request for request in model.requests if request.get("stream") is True]
            expected_history = [("user", QUESTION)]
            if mode == "resume":
                expected_history.extend([("assistant", "".join(CHUNKS)), ("user", "continue the same conversation")])
            if len(streams) != (2 if mode == "resume" else 1) or [
                (m["role"], m["content"]) for m in streams[-1]["messages"] if m["role"] != "system"
            ] != expected_history:
                raise ValueError("Missing prompt history or unexpected duplicate")
        elif mode in ("interrupt", "reject-once"):
            if not model.available or model.sent != 1 or model.outputs:
                raise ValueError(f"Unexpected new generation after {mode}")
        elif not model.available or model.sent != 2 or not model.outputs:
            raise ValueError(f"Missing tool or observation in {mode}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("harness", type=Path)
    args = parser.parse_args()
    for case in ["text", "resume", "allow-once", "reject-once", "dismiss", "headless", "interrupt"]:
        print(case, flush=True)
        check(args.harness.resolve(strict=True), case)
