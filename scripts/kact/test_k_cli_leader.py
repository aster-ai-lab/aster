"""Exercise K leader discovery and control using disposable local endpoints."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import socket
import struct
import subprocess
import tempfile
import threading
import unittest

import replay
from toolchain import EXE


def packet(item):
    body = json.dumps(item).encode()
    return struct.pack(">I", len(body)) + body


def receive(stream):
    size, = struct.unpack(">I", stream.read(4))
    if not 0 < size < 16384:
        raise ValueError("unexpected frame length")
    return json.loads(stream.read(size))


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires the K CLI")
class Leader(unittest.TestCase):
    def setUp(self):
        private = tempfile.TemporaryDirectory(prefix="ld-", dir="/tmp" if os.name == "posix" else None)
        self.home = Path(self.enterContext(private)).resolve()
        self.env = replay.test_environment(self.home, 0)
        self.app = self.home / ".aster"
        self.binary = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True) / ("aster" + EXE)
        self.lock = self.app / "leader.lock"
        self.sock = self.app / "leader.sock"

    def cli(self, *args, status=0):
        result = subprocess.run([self.binary, "leader", *args], cwd=self.home, env=self.env,
                                capture_output=True, stdin=-3, timeout=30)
        self.assertEqual(result.returncode, status, (args, result.stdout, result.stderr))
        return (result.stdout or result.stderr).decode()

    @contextmanager
    def peer(self, count=1, version=1, invalid=None, pid=2147483000, changed=False):
        self.app.mkdir(exist_ok=True)
        self.lock.write_text(str(pid))
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(str(self.sock))
        server.listen()
        server.settimeout(12)
        errors = []
        calls = []

        def serve():
            try:
                for index in range(count):
                    conn, _ = server.accept()
                    with conn, conn.makefile("rb") as stream:
                        conn.settimeout(8)
                        request = receive(stream)
                        self.assertEqual(request["type"], "register")
                        self.assertFalse(request["capabilities"]["yolo_mode"])
                        calls.append(request["client_type"])
                        if invalid:
                            conn.sendall(invalid)
                            continue
                        registered = dict(type="registered", client_id=70+index, leader_protocol_version=version,
                                          leader_capabilities=dict(control_v1=True), ready=False)
                        hello = packet(registered) + packet(dict(type="leader_ready"))
                        conn.sendall(hello[:2])
                        conn.sendall(hello[2:])
                        if version != 1:
                            self.assertEqual(receive(stream)["type"], "disconnect")
                            continue
                        control = receive(stream)
                        self.assertEqual(control["command"]["type"], "get_leader_info")
                        info = dict(type="leader_info", pid=pid + (index if changed else 0), socket_path=str(self.sock),
                                    lock_path=str(self.lock), leader_protocol_version=1, ws_url_suffix="",
                                    leader_binary_version="test", profiling_supported=False, profiling_compiled_in=False,
                                    cpu_profile_active=False, profile_formats=["svg"])
                        reply = dict(type="control_result", request_id="1", result={"Ok": info})
                        conn.sendall(packet(dict(type="pong")) + packet(reply | {"request_id": "other"}) + packet(reply))
                        self.assertEqual(receive(stream)["type"], "disconnect")
            except Exception as exc:
                errors.append(exc)
        task = threading.Thread(target=serve, daemon=True)
        task.start()
        try:
            yield calls
        finally:
            server.close()
            task.join(15)
            self.sock.unlink(missing_ok=True)
            self.assertFalse(task.is_alive())
            if errors:
                raise errors[0]

    def test_missing_profile_and_invalid_pid_have_no_side_effects(self):
        self.assertEqual(json.loads(self.cli("list", "--json")), [])
        self.assertIn("No leader", self.cli("list"))
        self.cli("info", "--json", status=1)
        for bad in ("4294967296", "xyz", "+"):
            self.cli("info", "--pid", bad, status=2)
        self.assertFalse(self.app.exists())

    @unittest.skipUnless(os.name == "posix", "POSIX filesystem sockets")
    def test_stale_locks_are_listed_and_only_defunct_records_are_cleaned(self):
        self.app.mkdir()
        self.lock.write_text("2147483000\n")
        other = self.app / "unrelated.lock"
        other.write_bytes(b"keep")
        link = self.app / "leader-other.lock"
        link.symlink_to(other)
        rows = json.loads(self.cli("list", "--json"))
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["classification"], "Stale")
        self.assertEqual(rows[0]["pidFromLock"], 2147483000)
        self.assertFalse(rows[0]["pidLive"])
        self.assertIn("cleaned up 1", self.cli("kill"))
        self.assertFalse(self.lock.exists())
        self.assertEqual(other.read_bytes(), b"keep")
        self.assertTrue(link.is_symlink())

    @unittest.skipUnless(os.name == "posix", "POSIX filesystem sockets")
    def test_partial_and_coalesced_frames_and_exact_pid_selection(self):
        with self.peer(2) as calls:
            row = json.loads(self.cli("info", "--json", "--pid", "2147483000"))
            self.assertEqual(row["classification"], "Reachable")
            self.assertEqual(row["pid"], 2147483000)
            self.assertEqual(row["clientId"], 71)
            self.assertEqual(row["info"]["pid"], 2147483000)
            self.assertFalse(row["info"]["cpu_profile_stopping"])
            self.assertIsNone(row["info"]["profile_started_at"])
        self.assertEqual(calls, ["grok-leader-discovery", "aster-leader-cli"])

    @unittest.skipUnless(os.name == "posix", "POSIX filesystem sockets")
    def test_malformed_frames_and_unsupported_protocols(self):
        for wire in (b"\x00" * 4, b"\xff" * 4, b"\x00\x00\x00\x20{", packet({"unexpected": 1})):
            with self.peer(invalid=wire):
                row, = json.loads(self.cli("list", "--json"))
                self.assertEqual(row["classification"], "Unreachable")
        for version in (0, 2):
            with self.peer(version=version):
                row, = json.loads(self.cli("list", "--json"))
                self.assertEqual(row["classification"], "UnsupportedProtocol")

    @unittest.skipUnless(os.name == "posix", "POSIX filesystem sockets")
    def test_peer_and_lock_mismatches_preserve_the_endpoint(self):
        with self.peer():
            self.lock.write_text("2147483001")
            self.assertIn("verification failed", self.cli("info", "--pid", "2147483001", status=1))
        with self.peer(2, changed=True):
            self.assertIn("changed", self.cli("info", "--json", status=1))
        with self.peer():
            self.assertIn("unverified", self.cli("kill", status=1))
            self.assertTrue(self.lock.exists() and self.sock.exists())

    @unittest.skipUnless(os.name == "posix", "POSIX control characters in filenames")
    def test_unreachable_files_are_preserved_and_console_output_is_plain(self):
        self.app.mkdir()
        marker = self.app / "leader-\x1b[3J.sock"
        marker.write_bytes(b"unrelated")
        self.assertNotIn("\x1b", self.cli("list"))
        self.cli("kill", status=1)
        self.assertEqual(marker.read_bytes(), b"unrelated")
