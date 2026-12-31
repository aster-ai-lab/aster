"""Replay the K Desktop Host Codex capability probe with a hermetic app-server."""

import json
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[2]
HOST = Path(os.environ.get("ASTER_K_DESKTOP_HOST", ""))
SESSION = "fixture-session-9"


def masked_frame(payload: bytes, mask: bytes = b"abcd") -> bytes:
    size = len(payload)
    if size < 126:
        header = bytes((0x81, 0x80 | size))
    elif size < 65536:
        header = bytes((0x81, 0xFE)) + struct.pack("!H", size)
    else:
        header = bytes((0x81, 0xFF)) + struct.pack("!Q", size)
    return header + mask + bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))


def read_frame(stream: socket.socket) -> dict:
    header = stream.recv(2)
    while header == b"\x89\x00":
        # The host pings idle observers while another client drives the UI.
        stream.sendall(b"\x8a\x80" + os.urandom(4))
        header = stream.recv(2)
    if len(header) != 2 or header[0] != 0x81:
        raise AssertionError(f"unexpected WebSocket frame {header!r}")
    size = header[1] & 0x7F
    if size == 126:
        size = struct.unpack("!H", stream.recv(2))[0]
    elif size == 127:
        size = struct.unpack("!Q", stream.recv(8))[0]
    data = b""
    while len(data) < size:
        chunk = stream.recv(size - len(data))
        if not chunk:
            raise EOFError("WebSocket closed mid-frame")
        data += chunk
    return json.loads(data)


def fixture(path: Path, *, compatible: bool, pagination: bool = True) -> Path:
    page_reply = ("result = {'turns': []}" if pagination else
                  "error = {'code': -32601, 'message': 'paginated_threads is not supported yet'}")
    resume_reply = ("result = {'thread': {'id': req['params']['threadId']}}" if pagination else page_reply)
    read_reply = (
        "result = {'thread': {'id': req['params']['threadId']}}"
        if compatible else
        "error = {'code': 'thread_read_unsupported', 'message': 'read-only probe unavailable'}"
    )
    path.write_text(
        f"#!{sys.executable}\n"
        "import json, os, sys\n"
        "log = os.path.join(os.environ['HOME'], 'probe.log')\n"
        "with open(os.path.join(os.environ['HOME'], 'env.log'), 'w', encoding='utf-8') as env_out:\n"
        "    env_out.write(os.environ.get('CODEX_HOME', ''))\n"
        "for raw in sys.stdin:\n"
        "    req = json.loads(raw)\n"
        "    with open(log, 'a', encoding='utf-8') as out:\n"
        "        out.write(json.dumps(req, separators=(',', ':')) + '\\n')\n"
        "    if req.get('method') == 'thread/read' and 'ANTHROPIC_API_KEY' in os.environ:\n"
        "        raise SystemExit(1)\n"
        "    method = req.get('method')\n"
        "    request_id = req.get('id')\n"
        "    if method == 'initialize':\n"
        "        result = {'serverInfo': {'version': 'fixture-codex-1.2.3'}}\n"
        "    elif method == 'initialized':\n"
        "        continue\n"
        f"    elif method == 'thread/read':\n        {read_reply}\n"
        "    elif method == 'thread/turns/list':\n"
        f"        {page_reply}\n"
        "    elif method == 'thread/resume':\n"
        f"        {resume_reply}\n"
        "    elif method == 'turn/start':\n"
        "        result = {'turn': {'id': 'fixture-turn-1'}}\n"
        "    else:\n"
        "        error = {'code': 'unexpected_probe_method', 'message': method or ''}\n"
        "    response = {'jsonrpc': '2.0', 'id': request_id}\n"
        "    response['error' if 'error' in locals() else 'result'] = error if 'error' in locals() else result\n"
        "    if 'error' in locals():\n"
        "        del error\n"
        "    if 'result' in locals():\n"
        "        del result\n"
        "    print(json.dumps(response, separators=(',', ':')), flush=True)\n",
        encoding="utf-8",
    )
    path.chmod(0o700)
    return path


def write_rollout(home: Path, workspace: Path):
    rollout = home / ".codex" / "sessions" / "2026" / "01" / "01"
    rollout.mkdir(parents=True)
    name = "rollout-2026-01-01T00-00-00-12345678-1234-1234-1234-123456789abc.jsonl"
    (rollout / name).write_text(
        json.dumps({
            "type": "event_msg",
            "payload": {"type": "user_message", "message": "previous", "cwd": str(workspace)},
        }) + "\n",
        encoding="utf-8",
    )


@unittest.skipUnless(HOST.is_file(), "set ASTER_K_DESKTOP_HOST to a built K Desktop Host")
class CodexProbe(unittest.TestCase):
    def start_host(self, binary: Path, home: Path, state: Path, port: int, *, strict: bool = False,
                   configured: bool = True, path: str | None = None, acp_env=None, cwd: Path = ROOT):
        env = dict(os.environ)
        env.update(
            ASTER_DESKTOP_TOKEN="codex-probe-token",
            ASTER_DESKTOP_STATE=str(state),
            ASTER_ACP_BIN="none",
            ASTER_STRICT_ISOLATION="1" if strict else "0",
            CODEX_HOME=str(home / "codex-home"),
            HOME=str(home),
            USERPROFILE=str(home),
        )
        if acp_env:
            env.update(acp_env)
        if configured:
            env["ASTER_CODEX_BIN"] = str(binary)
        else:
            env.pop("ASTER_CODEX_BIN", None)
            env.pop("CODEX_BIN", None)
            if path is not None:
                env["PATH"] = path
        process = subprocess.Popen(
            [str(HOST), "--port", str(port)],
            cwd=cwd,
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )
        self.addCleanup(self.stop_host, process)
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            try:
                stream = socket.create_connection(("127.0.0.1", port), timeout=2)
                stream.settimeout(5)
                break
            except OSError:
                if process.poll() is not None:
                    raise AssertionError(process.stderr.read().decode(errors="replace"))
                time.sleep(0.05)
        else:
            raise AssertionError(process.stderr.read().decode(errors="replace"))
        CodexProbe.upgrade(self, stream, port)
        return process, stream

    def upgrade(self, stream, port):
        stream.sendall(
            (f"GET /api/ws HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n"
             "Upgrade: websocket\r\nConnection: Upgrade\r\n"
             "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n").encode()
        )
        response = b""
        while b"\r\n\r\n" not in response:
            response += stream.recv(4096)
        self.assertIn(b"101 Switching Protocols", response)

    @staticmethod
    def stop_host(process):
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
        if process.stderr is not None:
            process.stderr.close()

    @staticmethod
    def rpc(stream: socket.socket, request_id: int, method: str, params: dict) -> dict:
        stream.sendall(masked_frame(json.dumps({
            "id": request_id, "method": method, "params": params,
        }, separators=(",", ":")).encode()))
        while True:
            response = read_frame(stream)
            if response.get("id") == request_id:
                return response

    def test_probe_is_read_only_and_reports_incompatible_candidate(self):
        with tempfile.TemporaryDirectory(prefix="K Codex probe ") as temp:
            root = Path(temp)
            home = root / "home"
            state = root / "state"
            workspace = root / "workspace"
            for directory in (home, state, workspace):
                directory.mkdir()
            for compatible, expected in ((True, "compatible"), (False, "incompatible")):
                with self.subTest(compatible=compatible):
                    binary = fixture(root / ("codex-ok.py" if compatible else "codex-old.py"), compatible=compatible)
                    (home / "probe.log").write_text("", encoding="utf-8")
                    process, stream = self.start_host(binary, home, state, 48910 if compatible else 48911)
                    try:
                        hello = self.rpc(stream, 1, "app.hello", {
                            "protocolVersion": 1, "clientName": "codex-probe-test", "session": "codex-probe-token",
                        })
                        self.assertEqual(hello["result"]["core"], "k")
                        result = self.rpc(stream, 2, "agents.probe", {
                            "agentId": "codex", "sessionId": SESSION, "cwd": str(workspace),
                        })["result"]
                        self.assertEqual(result["candidatePath"], str(binary))
                        self.assertEqual(result["candidateSource"], "configured")
                        self.assertEqual(result["candidatePaths"], [str(binary)])
                        self.assertEqual(result["version"], "fixture-codex-1.2.3")
                        self.assertEqual(result["capability"], expected)
                        self.assertEqual(result["originalSessionId"], SESSION)
                        self.assertFalse(result["mutatedOriginalSession"])
                        if compatible:
                            self.assertIsNone(result["failureReason"])
                        else:
                            self.assertEqual(result["failureReason"], "thread_read_unsupported")
                        calls = [json.loads(line) for line in (home / "probe.log").read_text().splitlines()]
                        self.assertEqual([call.get("method") for call in calls], [
                            "initialize", "initialized", "thread/read",
                        ] if not compatible else [
                            "initialize", "initialized", "thread/read", "thread/turns/list",
                        ])
                        self.assertTrue(all(call.get("params", {}).get("threadId", SESSION) == SESSION for call in calls))
                        self.assertNotIn("thread/resume", [call.get("method") for call in calls])
                        self.assertNotIn("thread/start", [call.get("method") for call in calls])
                        mismatch = self.rpc(stream, 3, "agents.probe", {
                            "agentId": "codex", "sessionId": SESSION, "cwd": str(workspace),
                            "candidatePath": str(root / "arbitrary-codex"),
                        })
                        self.assertEqual((mismatch.get("error") or {}).get("code"), "candidate_not_selected")
                    finally:
                        stream.close()
                        self.stop_host(process)

    def test_switch_and_retry_preserves_draft_and_original_session(self):
        with tempfile.TemporaryDirectory(prefix="K Codex switch ") as temp:
            root = Path(temp)
            home = root / "home"
            state = root / "state"
            workspace = root / "workspace"
            for directory in (home, state, workspace):
                directory.mkdir()
            write_rollout(home, workspace)
            binary = fixture(root / "codex-switch.py", compatible=True)
            process, stream = self.start_host(binary, home, state, 48912)
            try:
                hello = self.rpc(stream, 1, "app.hello", {
                    "protocolVersion": 1, "clientName": "codex-switch-test", "session": "codex-probe-token",
                })
                self.assertEqual(hello["result"]["core"], "k")
                result = self.rpc(stream, 2, "agents.switch_and_retry", {
                    "agentId": "codex",
                    "threadId": f"codex:{SESSION}",
                    "candidatePath": str(binary),
                    "cwd": str(workspace),
                    "draft": "Preserve this draft exactly 🌲",
                })["result"]
                self.assertEqual(result["status"], "started")
                self.assertEqual(result["originalSessionId"], SESSION)
                self.assertEqual(result["threadId"], f"codex:{SESSION}")
                self.assertEqual(result["draft"], "Preserve this draft exactly 🌲")
                self.assertTrue(result["mutatedOriginalSession"])
                time.sleep(0.2)
                calls = [json.loads(line) for line in (home / "probe.log").read_text().splitlines()]
                methods = [call.get("method") for call in calls]
                self.assertIn("thread/read", methods)
                self.assertIn("thread/turns/list", methods)
                self.assertIn("thread/resume", methods)
                self.assertIn("turn/start", methods)
                self.assertNotIn("thread/fork", methods)
                turns = [call for call in calls if call.get("method") == "turn/start"]
                self.assertEqual(len(turns), 1)
                self.assertEqual(turns[0]["params"]["threadId"], SESSION)
                self.assertEqual(turns[0]["params"]["input"][0]["text"], "Preserve this draft exactly 🌲")
            finally:
                stream.close()
                self.stop_host(process)

    def test_probe_enumerates_declared_path_candidates_in_stable_order(self):
        with tempfile.TemporaryDirectory(prefix="K Codex candidates ") as temp:
            root = Path(temp)
            home = root / "home"
            state = root / "state"
            workspace = root / "workspace"
            first_dir = root / "first bin"
            second_dir = root / "second bin"
            for directory in (home, state, workspace, first_dir, second_dir):
                directory.mkdir()
            first = fixture(first_dir / "codex", compatible=True)
            second = fixture(second_dir / "codex", compatible=False)
            process, stream = self.start_host(
                first, home, state, 48914, configured=False,
                path=f"{first_dir}:{second_dir}:{first_dir}",
            )
            try:
                hello = self.rpc(stream, 1, "app.hello", {
                    "protocolVersion": 1, "clientName": "codex-candidates-test", "session": "codex-probe-token",
                })
                self.assertEqual(hello["result"]["core"], "k")
                result = self.rpc(stream, 2, "agents.probe", {
                    "agentId": "codex", "sessionId": SESSION, "cwd": str(workspace),
                    "enumerateCandidates": True,
                })["result"]
                candidates = result["candidatePaths"]
                self.assertIn(str(first), candidates)
                self.assertIn(str(second), candidates)
                self.assertEqual(candidates.count(str(first)), 1)
                self.assertEqual(candidates.count(str(second)), 1)
                self.assertLess(candidates.index(str(first)), candidates.index(str(second)))
                results = {row["candidatePath"]: row for row in result["candidateResults"]}
                self.assertEqual(results[str(first)]["capability"], "compatible")
                self.assertIsNone(results[str(first)]["failureReason"])
                self.assertEqual(results[str(first)]["version"], "fixture-codex-1.2.3")
                self.assertEqual(results[str(second)]["version"], "fixture-codex-1.2.3")
                self.assertEqual(results[str(second)]["capability"], "incompatible")
                self.assertEqual(results[str(second)]["failureReason"], "thread_read_unsupported")
            finally:
                stream.close()
                self.stop_host(process)

    @unittest.skipIf(os.name == "nt", "fixture uses executable scripts")
    def test_versions_use_private_empty_homes_without_starting_sessions(self):
        with tempfile.TemporaryDirectory(prefix="Codex 版本 ") as temp:
            root = Path(temp)
            home, state = root / "home", root / "state"
            home.mkdir()
            state.mkdir()
            original = home / "codex-home"
            original.mkdir()
            cache = original / "models_cache.json"
            cache.write_bytes(b"untouched")
            expected = {}
            for version in ("0.144.5", "0.180.0-alpha.5.1"):
                folder = root / version
                folder.mkdir()
                binary = folder / "codex"
                binary.write_text(
                    f"#!{sys.executable}\n"
                    "import os,sys,pathlib\n"
                    "assert sys.argv[1:] == ['--version']\n"
                    "assert 'OPENAI_API_KEY' not in os.environ\n"
                    "cwd = pathlib.Path.cwd()\n"
                    "assert cwd == pathlib.Path(os.environ['CODEX_HOME']) == pathlib.Path.home()\n"
                    "assert not list(cwd.iterdir())\n"
                    "(cwd / 'models_cache.json').write_bytes(b'temporary')\n"
                    f"print('codex-cli {version}')\n", encoding="utf-8")
                binary.chmod(0o700)
                expected[str(binary)] = version
            path = os.pathsep.join(str(Path(binary).parent) for binary in expected)
            host, stream = self.start_host(None, home, state, 48924, configured=False, path=path,
                                           acp_env={"OPENAI_API_KEY": "synthetic-only"})
            try:
                self.rpc(stream, 1, "app.hello", {"protocolVersion": 1, "clientName": "versions",
                                                 "session": "codex-probe-token"})
                packet = self.rpc(stream, 2, "agents.probe", {
                    "agentId": "codex", "sessionId": None, "enumerateCandidates": True,
                })
                self.assertNotIn("error", packet)
                rows = packet["result"]["candidateResults"]
                found = {r["candidatePath"]: r for r in rows}
                for path, version in expected.items():
                    self.assertEqual(found[path]["version"], version)
                    self.assertEqual(found[path]["capability"], "unverified")
                self.assertEqual(cache.read_bytes(), b"untouched")
                self.assertEqual(list(state.rglob("models_cache.json")), [])
            finally:
                stream.close()
                self.stop_host(host)

    def test_invalid_explicit_codex_does_not_fall_back_to_path(self):
        with tempfile.TemporaryDirectory(prefix="K Codex explicit missing ") as temp:
            root = Path(temp)
            home = root / "home"
            state = root / "state"
            workspace = root / "workspace"
            for directory in (home, state, workspace):
                directory.mkdir()
            missing = root / "missing-codex"
            process, stream = self.start_host(missing, home, state, 48915, configured=True)
            try:
                self.rpc(stream, 1, "app.hello", {
                    "protocolVersion": 1, "clientName": "codex-explicit-missing-test", "session": "codex-probe-token",
                })
                result = self.rpc(stream, 2, "agents.probe", {
                    "agentId": "codex", "sessionId": SESSION, "cwd": str(workspace),
                    "enumerateCandidates": True,
                })["result"]
                self.assertEqual(result["candidatePaths"], [str(missing)])
                self.assertEqual(result["candidateResults"][0]["candidateSource"], "configured")
                self.assertEqual(result["candidateResults"][0]["failureReason"], "spawn_failed")
            finally:
                stream.close()
                self.stop_host(process)

    def test_switch_and_retry_rejects_incompatible_candidate_without_resume(self):
        with tempfile.TemporaryDirectory(prefix="K Codex incompatible switch ") as temp:
            root = Path(temp)
            home = root / "home"
            state = root / "state"
            workspace = root / "workspace"
            for directory in (home, state, workspace):
                directory.mkdir()
            write_rollout(home, workspace)
            binary = fixture(root / "codex-old.py", compatible=False)
            process, stream = self.start_host(binary, home, state, 48913)
            try:
                self.rpc(stream, 1, "app.hello", {
                    "protocolVersion": 1, "clientName": "codex-switch-test", "session": "codex-probe-token",
                })
                result = self.rpc(stream, 2, "agents.switch_and_retry", {
                    "agentId": "codex",
                    "threadId": f"codex:{SESSION}",
                    "candidatePath": str(binary),
                    "cwd": str(workspace),
                    "draft": "Keep this draft on rejection",
                })["result"]
                self.assertEqual(result["status"], "rejected")
                self.assertEqual(result["failureReason"], "thread_read_unsupported")
                self.assertEqual(result["originalSessionId"], SESSION)
                self.assertEqual(result["draft"], "Keep this draft on rejection")
                self.assertFalse(result["mutatedOriginalSession"])
                methods = [json.loads(line).get("method") for line in (home / "probe.log").read_text().splitlines()]
                self.assertIn("thread/read", methods)
                self.assertNotIn("thread/resume", methods)
                self.assertNotIn("turn/start", methods)
            finally:
                stream.close()
                self.stop_host(process)

    def test_codex_home_is_forwarded_and_stripped_by_strict_isolation(self):
        with tempfile.TemporaryDirectory(prefix="K Codex home ") as temp:
            root = Path(temp)
            binary = fixture(root / "codex.py", compatible=True)
            for strict, port in ((False, 48920), (True, 48921)):
                with self.subTest(strict=strict):
                    home = root / ("home-strict" if strict else "home-normal")
                    state = root / ("state-strict" if strict else "state-normal")
                    workspace = root / ("workspace-strict" if strict else "workspace-normal")
                    for directory in (home, state, workspace):
                        directory.mkdir()
                    process, stream = self.start_host(binary, home, state, port, strict=strict,
                                                      acp_env={"ANTHROPIC_API_KEY": "synthetic-only"})
                    try:
                        hello = self.rpc(stream, 1, "app.hello", {
                            "protocolVersion": 1, "clientName": "codex-home-test", "session": "codex-probe-token",
                        })
                        self.assertEqual(hello["result"]["core"], "k")
                        result = self.rpc(stream, 2, "agents.probe", {
                            "agentId": "codex", "sessionId": SESSION, "cwd": str(workspace),
                        })["result"]
                        self.assertEqual(result["capability"], "compatible")
                        observed = ((state if strict else home) / "env.log").read_text(encoding="utf-8")
                        expected = "" if strict else str(home / "codex-home")
                        self.assertEqual(observed, expected)
                    finally:
                        stream.close()
                        self.stop_host(process)

    def test_strict_isolation_setting_toggles_child_environment(self):
        with tempfile.TemporaryDirectory(prefix="K Codex setting ") as temp:
            root = Path(temp)
            home = root / "home"
            state = root / "state"
            workspace = root / "workspace"
            for directory in (home, state, workspace):
                directory.mkdir()
            binary = fixture(root / "codex-setting.py", compatible=True)
            process, stream = self.start_host(binary, home, state, 48922, strict=False)
            try:
                hello = self.rpc(stream, 1, "app.hello", {
                    "protocolVersion": 1, "clientName": "codex-setting-test", "session": "codex-probe-token",
                })
                self.assertEqual(hello["result"]["core"], "k")
                before = self.rpc(stream, 2, "settings.get", {})["result"]
                self.assertFalse(before["strictIsolation"])
                enabled = self.rpc(stream, 3, "settings.update", {
                    "patch": {"strictIsolation": True},
                })["result"]
                self.assertTrue(enabled["strictIsolation"])
                self.rpc(stream, 4, "agents.probe", {
                    "agentId": "codex", "sessionId": SESSION, "cwd": str(workspace),
                })
                self.assertEqual((state / "env.log").read_text(encoding="utf-8"), "")
                malformed = self.rpc(stream, 5, "settings.update", {
                    "patch": {"strictIsolation": "yes"},
                })
                self.assertEqual((malformed.get("error") or {}).get("code"), "bad_request")
                disabled = self.rpc(stream, 6, "settings.update", {
                    "patch": {"strictIsolation": False},
                })["result"]
                self.assertFalse(disabled["strictIsolation"])
                self.rpc(stream, 7, "agents.probe", {
                    "agentId": "codex", "sessionId": SESSION, "cwd": str(workspace),
                })
                self.assertEqual((home / "env.log").read_text(encoding="utf-8"), str(home / "codex-home"))
            finally:
                stream.close()
                self.stop_host(process)


if __name__ == "__main__":
    unittest.main()
