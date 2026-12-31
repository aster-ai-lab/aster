"""Exercise a real local K agent over stdio and authenticated WebSockets."""
import base64
from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import threading
import time
import unittest

import replay
from mcp_peer import serve
from toolchain import EXE


def rpc(key, method, **params):
    return json.dumps(dict(jsonrpc="2.0", id=key, method=method, params=params)).encode("utf-8")


def packet(data, opcode=1, final=True):
    length = len(data)
    mask = os.urandom(4)
    head = bytes([opcode | (128 if final else 0)])
    if length < 126:
        head += bytes([128 | length])
    elif length <= 65535:
        head += b"\xfe" + length.to_bytes(2, "big")
    else:
        head += b"\xff" + length.to_bytes(8, "big")
    return head + mask + bytes(v ^ mask[i % 4] for i, v in enumerate(data))


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires the K pair")
class Agent(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="Aster 代理 "))).resolve()
        self.cwd = self.root / "workspace"
        self.cwd.mkdir()
        model = self.enterContext(replay.ThreadingHTTPServer(("127.0.0.1", 0), replay.Model))
        model.requests = []
        thread = threading.Thread(target=model.serve_forever)
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(model.shutdown)
        self.env = replay.test_environment(self.root, model.server_port)
        self.env.update(ASTER_API_KEY="hermetic-agent-key",
                        GROK_ASTER_API_BASE_URL=f"http://127.0.0.1:{model.server_port}/v1")
        self.binary = Path(os.environ["ASTER_K_PAIR"]).resolve() / ("aster" + EXE)

    def test_stdio_rpc_and_eof(self):
        request = rpc("初始化", "initialize", protocolVersion=1, clientCapabilities={})
        output = subprocess.run([self.binary, "--no-auto-update", "agent", "stdio"],
                                cwd=self.cwd, env=self.env, input=request + b"\n",
                                capture_output=True, timeout=45)
        self.assertEqual(output.returncode, 0, output.stderr)
        replies = [json.loads(line) for line in output.stdout.splitlines()]
        self.assertEqual([item["id"] for item in replies if "id" in item], ["初始化"])
        self.assertEqual(next(item["result"]["protocolVersion"] for item in replies if "id" in item), 1)

    def test_stdio_approval_obeys_explicit_posture_and_managed_restrictions(self):
        init = rpc(1, "initialize", protocolVersion=1, clientCapabilities={})
        for flag, override, managed, expected in [
                ("", {}, False, "yolo"),
                ("", {"permissionPosture": "default"}, False, "default"),
                ("--always-approve", {}, False, "yolo"),
                ("--yolo", {}, False, "yolo"),
                ("--yolo", {"permissionPosture": "plan"}, False, "plan"),
                ("", {}, True, "default"),
                ("--always-approve", {}, True, "default")]:
            with self.subTest(flag=flag, override=override, managed=managed):
                if managed:
                    pin = self.root / ".aster/requirements.toml"
                    pin.parent.mkdir(exist_ok=True)
                    pin.write_text("[ui]\ndisable_bypass_permissions_mode = true\n")
                create = rpc(2, "session/new", cwd=str(self.cwd), mcpServers=[], _meta=override)
                command = [self.binary, "agent", *([flag] if flag else []), "stdio"]
                output = subprocess.run(command, env=self.env, cwd=self.cwd, capture_output=True,
                                        input=init + b"\n" + create + b"\n", timeout=45)
                self.assertEqual(output.returncode, 0, output.stderr[:300])
                replies = [json.loads(data) for data in output.stdout.splitlines()]
                [opened] = [r for r in replies if r.get("id") == 2]
                self.assertEqual(opened["result"]["modes"]["currentModeId"], expected)

    def test_explicit_empty_agent_never_falls_back_to_sibling(self):
        output = subprocess.run([self.binary, "--no-auto-update", "agent", "stdio"],
                                cwd=self.cwd, env=dict(self.env, ASTER_ACP_AGENT_BIN=""),
                                input=b"", capture_output=True, timeout=45)
        self.assertEqual((output.returncode, output.stdout), (1, b""))
        self.assertIn(b"no agent backend available", output.stderr)

    @unittest.skipUnless(os.name == "posix", "executable shell fixture")
    def test_external_stdio_argv_streams_and_exit_status(self):
        external = self.root / "外部 ACP"
        external.write_text('#!/bin/sh\nprintf "%s\\n" "$@"\ncat\nexit 17\n', encoding="utf-8")
        external.chmod(0o700)
        incoming = b"line one\r\nline two\n"
        output = subprocess.run([self.binary, "--no-auto-update", "agent", "--model", "mock/gpt",
                                 "--effort", "High", "stdio"], cwd=self.cwd,
                                env=dict(self.env, ASTER_ACP_AGENT_BIN=str(external)),
                                input=incoming, capture_output=True, timeout=45)
        expected = ["--reasoning-effort", "high", "--cwd", str(self.cwd),
                    "--model", "mock/gpt", "--config", self.env["ASTER_CONFIG"]]
        self.assertEqual(output.stdout, ("\n".join(expected) + "\n").encode("utf-8") + incoming)
        self.assertEqual(output.returncode, 1)
        self.assertEqual(output.stderr, b"Error: Aster Code ACP exited: exit status: 17\n")

    @unittest.skipUnless(os.name == "posix", "executable shell fixture")
    def test_stdio_rejects_mismatched_sibling_before_forwarding(self):
        cli = self.root / "aster"
        shutil.copy2(self.binary, cli)
        sibling = self.root / "aster-acp"
        sibling.write_text('#!/bin/sh\nif [ "$1" = "--build-id" ]; then echo mismatch; else cat; fi\n',
                           encoding="utf-8")
        sibling.chmod(0o700)
        output = subprocess.run([cli, "--no-auto-update", "agent", "stdio"], cwd=self.cwd,
                                env=self.env, input=b"never forward", capture_output=True, timeout=45)
        self.assertEqual((output.returncode, output.stdout), (1, b""))
        self.assertIn(b"different build identities", output.stderr)

    def stop(self):
        self.proc.terminate()
        self.proc.communicate(timeout=20)

    def start(self):
        with closing(socket.socket()) as reservation:
            reservation.bind(("127.0.0.1", 0))
            self.addr = reservation.getsockname()
        bind = "%s:%d" % self.addr
        self.proc = subprocess.Popen([self.binary, "--no-auto-update", "agent", "serve", "--bind", bind,
                                      "--secret", "hermetic+value"], cwd=self.cwd, env=self.env,
                                     stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.addCleanup(self.stop)

    def connect(self, status=101, token="hermetic+value", path="/ws"):
        end = time.monotonic() + 30
        while True:
            if self.proc.poll() is not None:
                self.fail(self.proc.communicate())
            try:
                stream = self.enterContext(socket.create_connection(self.addr, timeout=5))
                break
            except OSError:
                if time.monotonic() >= end:
                    raise
                time.sleep(.04)
        stream.settimeout(20)
        source = self.enterContext(stream.makefile("rb"))
        key = base64.b64encode(os.urandom(16))
        auth = "" if token is None else f"Authorization: Bearer {token}\r\n"
        stream.sendall((f"GET {path} HTTP/1.1\r\nHost: {self.addr[0]}:{self.addr[1]}\r\n"
                        f"Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Key: {key.decode('ascii')}\r\n"
                        f"Sec-WebSocket-Version: 13\r\n{auth}\r\n").encode("ascii"))
        header = source.readline()
        self.assertIn(f" {status} ".encode("ascii"), header)
        fields = {}
        while True:
            line = source.readline()
            if line == b"\r\n":
                break
            self.assertTrue(line)
            name, value = line.split(b":", 1)
            fields[name.lower()] = value.strip()
        if status == 101:
            expected = hashlib.sha1(key + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest()
            self.assertEqual(fields[b"sec-websocket-accept"], base64.b64encode(expected))
        return stream, source

    def receive(self, peer, opcode=1, notifications=None):
        stream, source = peer
        end = time.monotonic() + 40
        for _ in range(256):
            if time.monotonic() >= end:
                self.fail("WebSocket reply deadline exceeded")
            header = source.read(2)
            self.assertEqual(len(header), 2)
            kind, size = header
            self.assertFalse(size & 128)
            if size >= 126:
                size = int.from_bytes(source.read(2 if size == 126 else 8), "big")
            self.assertLessEqual(size, 67108864)
            data = source.read(size)
            self.assertEqual(len(data), size)
            if kind == 137:
                stream.sendall(packet(data, 10))
                continue
            self.assertEqual(kind, 128 | opcode, data[:80])
            if opcode != 1:
                return data
            value = json.loads(data)
            if "id" in value:
                return value
            if notifications is not None:
                notifications.append(value)
        self.fail("No response")

    def call(self, peer, key, method, **params):
        peer[0].sendall(packet(rpc(key, method, **params)))
        reply = self.receive(peer)
        self.assertEqual(reply["id"], key)
        return reply

    def test_persistent_listener_does_not_adopt_workspace_provider(self):
        workspace_config = self.cwd / ".aster/config.acl"
        workspace_config.parent.mkdir()
        shutil.copyfile(self.env.pop("ASTER_CONFIG"), workspace_config)
        self.env.pop("ASTER_API_KEY")
        self.start()
        peer = self.connect()
        init = self.call(peer, 1, "initialize", protocolVersion=1, clientCapabilities={})["result"]
        self.assertTrue(init["_meta"]["grokShell"])
        self.assertNotIn("mock/gpt", json.dumps(init["_meta"]["modelState"]))
        self.assertIsNone(init["_meta"]["defaultAuthMethodId"])
        self.assertTrue((self.root / ".aster/shell-agent.log").is_file())

    def test_websocket_mcp_session_keeps_connection_after_async_discovery(self):
        """A session completed after MCP discovery retains its opening connection."""
        with serve("http", "synthetic-mcp-result", delay=.5) as (peer, declarations):
            self.start()
            first = self.connect()
            init = rpc(1, "initialize", protocolVersion=1, clientCapabilities={})
            first[0].sendall(packet(init))
            self.assertEqual(self.receive(first)["result"]["protocolVersion"], 1)
            self.assertEqual(self.call(first, 2, "authenticate", methodId="aster.api_key")["result"], {})
            params = dict(cwd=str(self.cwd), mcpServers=declarations)
            first[0].sendall(packet(rpc(3, "session/new", **params)))

            # The delayed HTTP discovery keeps the original request pending
            # while B connects and becomes the newest WebSocket generation.
            second = self.connect()
            second[0].sendall(packet(init))
            self.assertEqual(self.receive(second)["result"]["protocolVersion"], 1)
            self.assertEqual(self.call(second, 2, "authenticate", methodId="aster.api_key")["result"], {})
            sid_b = self.call(second, 3, "session/new", cwd=str(self.cwd), mcpServers=[])["result"]["sessionId"]

            first_packets = []
            opened = self.receive(first, notifications=first_packets)
            self.assertEqual(opened["id"], 3)
            sid_a = opened["result"]["sessionId"]
            self.assertEqual(peer.counters["initialize"], 1)
            self.assertEqual(peer.counters["tools/list"], 1)

            first[0].sendall(packet(rpc(4, "session/prompt", sessionId=sid_a,
                                      prompt=[{"type": "text", "text": "MCP connection A"}],
                                      _meta={"promptId": "mcp-connection-a"})))
            second[0].sendall(packet(rpc(4, "session/set_mode", sessionId=sid_b, modeId="default")))
            second_packets = []
            self.assertEqual(self.receive(second, notifications=second_packets)["id"], 4)
            response = self.receive(first, notifications=first_packets)
            self.assertEqual(response.get("id"), 4)
            self.assertIn("result", response, response)
            second[0].sendall(packet(rpc(5, "session/set_mode", sessionId=sid_b, modeId="default")))
            self.assertEqual(self.receive(second, notifications=second_packets)["id"], 5)
            leaked = [packet for packet in second_packets
                      if sid_a in json.dumps(packet, ensure_ascii=False)]
            self.assertFalse(leaked, leaked)
            self.assertTrue(any(packet.get("params", {}).get("sessionId") == sid_a
                                for packet in first_packets if isinstance(packet, dict)), first_packets)

    def test_websocket_transport_authorization_does_not_sign_in_to_the_agent(self):
        self.env.pop("ASTER_API_KEY")
        self.start()
        peer = self.connect()
        init = self.call(peer, 1, "initialize", protocolVersion=1, clientCapabilities={})["result"]
        self.assertTrue(init["_meta"]["grokShell"])
        self.assertIsNone(init["_meta"]["defaultAuthMethodId"])
        self.assertEqual([m["id"] for m in init["authMethods"]], ["aster"])
        invalid = self.call(peer, 2, "authenticate", methodId="bogus")
        self.assertEqual(invalid["error"]["code"], -32602)
        unavailable = self.call(peer, 3, "authenticate", methodId="aster.api_key")
        self.assertEqual(unavailable["error"]["code"], -32000)
        new = self.call(peer, 4, "session/new", cwd=str(self.cwd), mcpServers=[])
        self.assertEqual(new["error"], {"code": -32000, "message": "Authentication required",
                                        "data": "no auth method id provided"})

    def test_websocket_close_preserves_session_for_resume(self):
        self.start()
        peer = self.connect()
        init = self.call(peer, 1, "initialize", protocolVersion=1, clientCapabilities={})["result"]
        self.assertEqual(init["_meta"]["defaultAuthMethodId"], "aster.api_key")
        self.assertEqual(set(init["agentCapabilities"]["sessionCapabilities"]), {"close", "resume", "list"})
        self.assertEqual([m["id"] for m in init["authMethods"]], ["aster.api_key", "aster"])
        listing = self.call(peer, 2, "session/list")["result"]
        self.assertEqual(listing, {"sessions": [], "_meta": {
            "aster/facets": {"scope": "window", "keys": []}, "aster/partial": {"conversations": False}}})
        self.assertEqual(self.call(peer, 3, "authenticate", methodId="aster.api_key")["result"], {})
        params = dict(cwd=str(self.cwd), mcpServers=[])
        created = self.call(peer, 4, "session/new", **params)["result"]
        sid = created["sessionId"]
        self.assertEqual(created["_meta"]["aster/sessionDetail"]["sessionId"], sid)
        for n, outcome in [(5, "closed"), (6, "notResident")]:
            reply = self.call(peer, n, "session/close", sessionId=sid)
            self.assertEqual(reply["result"], {"_meta": {"aster/closeOutcome": outcome}})
        invalid = self.call(peer, 7, "session/resume", sessionId="absent", **params)
        self.assertEqual(invalid["error"]["code"], -32603)
        self.assertEqual(invalid["error"]["data"]["code"], "FS_NOT_FOUND")
        restored = self.call(peer, 8, "session/resume", sessionId=sid, **params)["result"]
        self.assertEqual(restored["_meta"]["aster/sessionDetail"]["sessionId"], sid)
        self.assertEqual(restored["models"]["currentModelId"], created["models"]["currentModelId"])

    def test_authentication_fragmented_frames_and_reconnection(self):
        self.start()
        marker = self.root / ".aster/shell-agent.log"
        self.connect(401, None)
        self.connect(401, "wrong", "/ws?server-key=hermetic%2Bvalue")
        self.assertFalse(marker.exists())
        first = self.connect(token=None, path="/ws?server-key=hermetic%2Bvalue")
        init = rpc(1, "initialize", protocolVersion=1, clientCapabilities={})
        first[0].sendall(packet(init[:8], 1, False) + packet(b"hello", 9) + packet(init[8:], 0))
        self.assertEqual(self.receive(first, 10), b"hello")
        result = self.receive(first)
        self.assertEqual(result["id"], 1)
        self.assertEqual(result["result"]["protocolVersion"], 1)
        first[0].sendall(packet(rpc(2, "session/new", cwd=str(self.cwd), mcpServers=[]), opcode=2))
        created = self.receive(first)
        self.assertIn("result", created)
        session = created["result"]["sessionId"]
        second = self.connect()
        first[0].sendall(packet(rpc(1, "session/set_mode", sessionId=session, modeId="default")))
        second[0].sendall(packet(init))
        self.assertEqual(self.receive(second)["result"]["protocolVersion"], 1)
        reply = self.receive(first)
        self.assertEqual(reply["id"], 1)
        self.assertIn("result", reply)
        self.assertNotIn("protocolVersion", reply["result"] or {})
        first[0].sendall(packet(b"", 8))
        self.assertEqual(self.receive(first, 8), b"")
        second[0].sendall(packet(rpc("same", "session/set_mode", sessionId=session, modeId="default")))
        last = self.receive(second)
        self.assertEqual(last["id"], "same")
        self.assertIn("result", last)
        self.assertEqual(marker.read_text(encoding="utf-8").splitlines(), ["constructed in-process shell agent"])
