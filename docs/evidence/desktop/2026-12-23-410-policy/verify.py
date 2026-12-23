"""Verify launch and restart account decisions using a disposable Cursor fixture."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile


def initialize(binary, root, env, *flags):
    request = {"jsonrpc": "2.0", "id": 1, "method": "initialize",
               "params": {"protocolVersion": 1, "clientCapabilities": {}}}
    with subprocess.Popen(
        [binary, "--desktop-catalog", "--cwd", root / "project", "--config", root / "config.acl", *flags],
        cwd=root, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, encoding="utf-8",
    ) as proc:
        try:
            proc.stdin.write(json.dumps(request) + "\n")
            proc.stdin.flush()
            for line in proc.stdout:
                reply = json.loads(line)
                if reply.get("id") == 1:
                    models = reply["result"]["_meta"]["modelState"]["availableModels"]
                    return {model["modelId"] for model in models}
            raise AssertionError("Missing initialize reply")
        finally:
            proc.kill()


def check(binary, root):
    for name in ["project", "fixture", "tmp"]:
        (root / name).mkdir()
    files = {
        "config.acl": '''
import_accounts = ["cursor"]
default_model = "mock/test"
providers "mock" {
  protocol = "openai"
  base_url = "http://127.0.0.1:1/v1"
  api_key = "synthetic"
  models "test" {}
}
''',
        "fixture/cli-config.json": '{"authInfo":{"email":"test@example.com","authId":"fixture","userId":"fixture"}}',
        "fixture/key": "synthetic-only",
        "fixture/models": "Available models\n\nauto - Auto (current, default)\n",
    }
    for name, text in files.items():
        (root / name).write_text(text, encoding="utf-8")
    env = {
        "PATH": os.environ["PATH"], "HOME": str(root), "ASTER_HOME": str(root / ".aster"),
        "ASTER_STATE_HOME": str(root / ".state"), "TMPDIR": str(root / "tmp"),
        "ASTER_CURSOR_HOME": str(root / "fixture"), "ASTER_CURSOR_TOKEN_FILE": str(root / "fixture/key"),
        "ASTER_CURSOR_MODELS_FILE": str(root / "fixture/models"), "ASTER_PREFER_CURSOR": "1",
    }
    allowed = initialize(binary, root, env)
    assert "mock/test" in allowed and any(m.startswith("cursor/") for m in allowed)
    for _ in range(2):
        assert initialize(binary, root, env, "--deny-account-imports") == {"mock/test"}
    for extra in [["--deny-account-imports", "--import-accounts", "cursor"],
                  ["--import-accounts", "cursor", "--deny-account-imports"]]:
        result = subprocess.run([binary, *extra, "--list-provider-settings"], env=env,
                                cwd=root, capture_output=True, timeout=15, check=False)
        assert result.returncode != 0 and not result.stdout and b"conflicts" in result.stderr
    for name, text in files.items():
        assert (root / name).read_text(encoding="utf-8") == text
    print("Allowed, denied, restarted, two conflicting launches and unchanged fixture passed")


if __name__ == "__main__":
    signal.signal(signal.SIGALRM, lambda *_: sys.exit("Account test timed out"))
    signal.alarm(90)
    with tempfile.TemporaryDirectory() as temp:
        check(Path(sys.argv[1]).resolve(), Path(temp))
