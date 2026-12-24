"""Check native session tool discovery with an isolated local stdio fixture."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile

binary = Path(sys.argv[1]).resolve()
fixture = Path("crates/code/core/tests/fixtures/mcp_fake_server.rs").resolve()
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    project = root / "project"
    project.mkdir()
    server = root / "server"
    subprocess.run(["rustc", "--edition=2021", fixture, "-o", server], check=True)
    config = root / "config.acl"
    config.write_text('''
default_model = "mock/test"
providers "mock" {
  protocol = "openai"
  base_url = "http://127.0.0.1:1/v1"
  api_key = "synthetic"
  models "test" {}
}
mcp_servers "books" {
  transport = "stdio"
  command = "%s"
  enabled = true
}
''' % server, encoding="utf-8")
    env = {"PATH": os.environ["PATH"], "HOME": tmp, "ASTER_HOME": tmp}
    with subprocess.Popen([binary, "--desktop-catalog", "--cwd", project, "--config", config],
                          cwd=root, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          text=True, encoding="utf-8") as process:
        def send(i, method, params):
            request = {"id": i, "jsonrpc": "2.0", "method": method, "params": params}
            print(json.dumps(request), file=process.stdin, flush=True)

        signal.signal(signal.SIGALRM, lambda *_: sys.exit("ACP timeout"))
        signal.alarm(20)
        try:
            send(1, "initialize", {"protocolVersion": 1, "clientCapabilities": {}})
            for line in process.stdout:
                message = json.loads(line)
                assert "error" not in message, message.get("error")
                if message.get("id") == 1:
                    send(2, "session/new", {"cwd": str(project), "mcpServers": []})
                if message.get("id") == 2:
                    session = message["result"]["sessionId"]
                if message.get("method") == "_aster/session/tooling/update":
                    data = message["params"]
                    assert data["sessionId"] == session
                    assert data["schema"] == "aster.acp.session-tooling.v1"
                    assert not data["unavailable"], data["unavailable"]
                    assert "mcp__books__lookup" in [tool["name"] for tool in data["tools"]], data["unavailable"]
                    print("Native MCP tool announced")
                    break
            else:
                sys.exit("Missing tool inventory")
        finally:
            signal.alarm(0)
            process.terminate()
