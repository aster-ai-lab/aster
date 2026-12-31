"""Drive isolated MCP discovery and call failures through the stdio ACP transport."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import unittest

from session_contracts import Peer
from tool_contracts import Playback, Spec, ThreadingHTTPServer, send
from toolchain import EXE


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires K ACP")
class McpRecovery(unittest.TestCase):
    def setUp(self):
        tmp = self.enterContext(tempfile.TemporaryDirectory(prefix="Connector 冷启动 "))
        self.root = Path(tmp).resolve()
        model = self.model = self.enterContext(ThreadingHTTPServer(("127.0.0.1", 0), Playback))
        threading.Thread(target=model.serve_forever, daemon=True).start()
        self.addCleanup(model.shutdown)
        model.debug = False
        acl = ('default_model="local/fixture"\nproviders "local" { api_key="synthetic" '
               f'base_url="http://127.0.0.1:{model.server_port}/v1" models "fixture" {{}} }}\n'
               'memory { llm_extraction=false }\n')
        binary = Path(os.environ["ASTER_K_PAIR"]).resolve() / ("aster-acp" + EXE)
        self.peer = self.enterContext(Peer(binary, self.root, acl=acl))
        self.server = self.root / "peer.py"
        self.server.write_text("""import json, sys, time
from pathlib import Path
Path(__file__).with_suffix(".started").touch()
marker = Path(__file__).with_suffix(".delay")
if marker.exists():
    marker.unlink()
    time.sleep(10)
for line in sys.stdin:
    request = json.loads(line)
    if "id" not in request:
        continue
    if request["method"] == "initialize":
        result = {"protocolVersion":"2025-03-26","capabilities":{"tools":{}},
                  "serverInfo":{"name":"lab","version":"1"}}
    elif request["method"] == "tools/list":
        result = {"tools":[{"name":"probe","inputSchema":{"type":"object"}}]}
    else:
        action = request["params"]["arguments"]["action"]
        if action == "crash":
            sys.exit(2)
        if action == "cancel":
            Path(__file__).with_suffix(".calling").touch()
        if action in ("timeout","cancel"):
            time.sleep(10)
        result = {"content":[{"type":"text","text":"probe-result"}]}
    print(json.dumps({"jsonrpc":"2.0","id":request["id"],"result":result}), flush=True)
""", encoding="utf-8")
        self.params = dict(cwd=str(self.peer.workspace), mcpServers=[
            dict(name="lab", type="stdio", command=sys.executable, args=[str(self.server)],
                 _meta={"aster/startupTimeoutSecs": 1, "aster/toolTimeoutSecs": 2})])

    def test_user_config_accepts_startup_timeout(self):
        self.server.with_suffix(".delay").touch()
        root = self.root / "configured"
        root.mkdir()
        acl = (self.root / "isolated.acl").read_text(encoding="utf-8")
        acl += ('mcp_servers "lab" {\n transport = "stdio"\n command = ' + json.dumps(sys.executable)
                + '\n args = [' + json.dumps(str(self.server)) + ']\n startup_timeout_secs = 30\n}\n')
        binary = Path(os.environ["ASTER_K_PAIR"]).resolve() / ("aster-acp" + EXE)
        peer = Peer(binary, root, acl=acl, user_layer=True)
        self.addCleanup(peer.close)
        info = peer.rpc("initialize", dict(protocolVersion=1, clientCapabilities={}))["result"]
        self.assertEqual(info["_meta"]["configuredMcpServers"], ["lab"])
        opened = peer.rpc("session/new", dict(cwd=str(peer.workspace), mcpServers=[]))["result"]
        status, = opened["_meta"]["mcpServers"]
        self.assertEqual(status["state"], "ready")
        self.check_probe(peer, opened["sessionId"])

    def check_probe(self, peer, sid):
        self.assertIn("result", peer.rpc("session/set_mode", dict(sessionId=sid, modeId="yolo")))
        self.model.active = Spec("success", "mcp__lab__probe", {"action": "success"})
        self.model.sent, self.model.outputs = 0, []
        result = peer.rpc("session/prompt", dict(sessionId=sid, prompt=[dict(type="text", text="probe")]))
        self.assertEqual(result["result"]["stopReason"], "end_turn")
        self.assertIn("probe-result", self.model.outputs[-1])

    def test_default_startup_allows_slow_peer(self):
        self.server.with_suffix(".delay").touch()
        del self.params["mcpServers"][0]["_meta"]["aster/startupTimeoutSecs"]
        opened = self.peer.rpc("session/new", self.params)["result"]
        status, = opened["_meta"]["mcpServers"]
        self.assertEqual(status["state"], "ready")
        self.assertFalse(self.server.with_suffix(".delay").exists())

    def test_same_session_retries_initialization(self):
        self.server.with_suffix(".delay").touch()
        self.params["_meta"] = {"aster/requireAllMcpServers": False}
        opened = self.peer.rpc("session/new", self.params)["result"]
        sid = opened["sessionId"]
        failure, = opened["_meta"]["mcpServers"]
        self.assertEqual(failure["reason_code"], "initialize_timeout")
        self.assertTrue(failure["retryable"])
        events = []
        result = self.peer.rpc("session/prompt", dict(sessionId=sid, prompt=[dict(type="text", text="/mcp")]),
                               notifications=events)["result"]
        self.assertEqual(result["_meta"]["usage"]["modelCalls"], 0)
        tools = [e["params"] for e in events if e["method"] == "_aster/session/tooling/update"]
        self.assertEqual(tools[-1]["sessionId"], sid)
        self.assertIn("mcp__lab__probe", json.dumps(tools[-1]))
        self.check_probe(self.peer, sid)

    def test_invalid_config_names_field_without_value(self):
        binary = Path(os.environ["ASTER_K_PAIR"]).resolve() / ("aster-acp" + EXE)
        for key in ("foo_bar", "startup_timeout_secs"):
            root = self.root / key
            root.mkdir()
            acl = 'mcp_servers "lab" {\n command = "fixture"\n ' + key + ' = "synthetic-value"\n}\n'
            peer = Peer(binary, root, acl=acl)
            self.addCleanup(peer.close)
            error = peer.rpc("initialize", dict(protocolVersion=1, clientCapabilities={}))["error"]
            self.assertIn(key, error["message"])
            self.assertIn("lab", error["message"])
            self.assertNotIn("synthetic-value", error["message"])

    def test_workspace_retry_requires_current_trust(self):
        config = self.peer.workspace / ".aster" / "config.acl"
        config.parent.mkdir(exist_ok=True)
        acl = ('mcp_servers "lab" {\n transport = "stdio"\n command = ' + json.dumps(sys.executable)
               + '\n args = [' + json.dumps(str(self.server)) + ']\n}\n')
        config.write_text(acl, encoding="utf-8")
        binary = Path(os.environ["ASTER_K_PAIR"]).resolve() / ("aster-acp" + EXE)
        marker = self.server.with_suffix(".started")
        def trust(*args):
            return subprocess.check_output([binary, "--cwd", self.peer.workspace, *args],
                                           env=self.peer.env, cwd=self.peer.workspace, timeout=20, text=True)

        for phase in ("pending", "changed"):
            if phase == "changed":
                trust("--trust-workspace-mcp", "all")
                self.assertIn("trusted", trust("--list-workspace-mcp"))
                config.write_text(acl.replace(']\n', ', "extra"]\n'), encoding="utf-8")
            self.assertIn("pending", trust("--list-workspace-mcp"))
            with Peer(binary, self.root) as peer:
                opened = peer.rpc("session/new", dict(cwd=str(peer.workspace), mcpServers=[]))["result"]
                params = dict(sessionId=opened["sessionId"], prompt=[dict(type="text", text="/mcp")])
                events = []
                self.assertIn("result", peer.rpc("session/prompt", params, notifications=events))
                self.assertNotIn("mcp__lab__probe", json.dumps(events))
                self.assertFalse(marker.exists(), phase)

    def test_call_outcomes(self):
        sid = self.peer.rpc("session/new", self.params)["result"]["sessionId"]
        self.assertIn("result", self.peer.rpc("session/set_mode", dict(sessionId=sid, modeId="yolo")))
        for action, expected in [("success", "probe-result"), ("crash", "reason_code=process_exited"),
                                 ("success", "probe-result"), ("timeout", "reason_code=call_timeout"),
                                 ("success", "probe-result"), ("cancel", "reason_code=cancelled")]:
            self.model.active = Spec(action, "mcp__lab__probe", {"action": action})
            self.model.sent, self.model.outputs = 0, []
            params = dict(sessionId=sid, prompt=[dict(type="text", text=action)])
            if action != "cancel":
                events = []
                result = self.peer.rpc("session/prompt", params, notifications=events)["result"]
                self.assertEqual(result["stopReason"], "end_turn")
                updates = [e for e in events if e.get("params", {}).get("update", {}).get("sessionUpdate") == "tool_call_update"]
                for output in [self.model.outputs[-1], json.dumps(updates)]:
                    self.assertIn(expected, output)
                    self.assertNotIn("trust was revoked", output)
                    if action == "timeout":
                        self.assertIn("timed out after 2s", output)
                continue
            self.peer.request += 1
            send(self.peer, dict(id=self.peer.request, method="session/prompt", params=params))
            deadline = time.monotonic() + 10
            while not self.server.with_suffix(".calling").exists():
                self.assertLess(time.monotonic(), deadline)
                time.sleep(.01)
            send(self.peer, dict(method="session/cancel", params=dict(sessionId=sid)))
            events = []
            while True:
                packet = self.peer.messages.get(timeout=15)
                if packet.get("id") == self.peer.request:
                    self.assertEqual(packet["result"]["stopReason"], "cancelled")
                    break
                events.append(packet)
            self.assertIn(expected, json.dumps(events))
            self.assertNotIn("reason_code=trust_revoked", json.dumps(events))
            self.assertEqual(self.model.sent, 1)
