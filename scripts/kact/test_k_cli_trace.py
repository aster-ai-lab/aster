"""Verify K trace archives and proxy receipts with disposable sessions only."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import threading
import unittest

import replay
from toolchain import EXE


class Storage(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def answer(self, code, item):
        data = json.dumps(item).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.server.calls.append((self.command, self.path, self.headers, b""))
        self.answer(200, self.server.user)

    def do_POST(self):
        data = self.rfile.read(int(self.headers["Content-Length"]))
        self.server.calls.append((self.command, self.path, self.headers, data))
        receipt = dict(bucket="isolated", path=self.headers["X-Storage-Path"], size=len(data),
                       generation=1, content_type="application/gzip")
        self.answer(self.server.status, receipt | self.server.overrides)


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires the K CLI")
class Traces(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="K trace 会话 "))).resolve()
        self.env = replay.test_environment(self.home, 0)
        self.binary = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True) / ("aster" + EXE)
        self.sid = "bcea3abb-8515-46d3-8382-3a7dbf90e531"
        self.app = self.home / ".aster"
        self.config = self.app / "config.toml"
        self.folder = self.app / "sessions/any" / self.sid
        self.folder.mkdir(parents=True)
        self.long = "nested/" + "z" * 83 + ".txt"
        (self.folder / "nested").mkdir()
        (self.folder / self.long).write_text("多轮", encoding="utf-8")
        (self.folder / "updates.jsonl").write_bytes(b'{"role":"test"}\n')
        self.default = self.app / "trace-exports" / (self.sid + ".tar.gz")
        self.srv = self.enterContext(ThreadingHTTPServer(("127.0.0.1", 0), Storage))
        self.srv.calls = []
        self.srv.overrides = {}
        self.srv.user = dict(userId="synthetic", codingDataRetentionOptOut=False)
        self.srv.status = 200
        self.env.update(GROK_CLI_CHAT_PROXY_BASE_URL=f"http://127.0.0.1:{self.srv.server_port}/v1",
                        GROK_TELEMETRY_TRACE_UPLOAD="true", GROK_DEPLOYMENT_KEY="fake-deployment")
        threading.Thread(target=self.srv.serve_forever, args=(0.02,), daemon=True).start()
        self.addCleanup(self.srv.shutdown)

    def run_trace(self, *options, status=0, sid=None):
        result = subprocess.run([self.binary, "trace", sid or self.sid, "--json", *options],
                                cwd=self.home, env=self.env, capture_output=True, stdin=-3, timeout=25)
        self.assertEqual(result.returncode, status, (result.stdout, result.stderr))
        for value in (b"fake-deployment", b"dummy-private"):
            self.assertNotIn(value, result.stdout + result.stderr)
        return json.loads(result.stdout) if result.stdout else None

    def read_bundle(self, data):
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
            names = archive.getnames()
            self.assertEqual(len(names), len(set(names)))
            self.assertTrue(all(n.startswith(self.sid + "/") and ".." not in n.split("/") for n in names))
            files = {n.split("/", 1)[1]: archive.extractfile(n).read() for n in names}
        self.assertEqual(files[self.long].decode(), "多轮")
        self.assertEqual(files["updates.jsonl"], b'{"role":"test"}\n')
        for value in (b"fake-deployment", b"dummy-private"):
            self.assertNotIn(value, b"".join(files.values()))
        meta = json.loads(files["export_metadata.json"])
        self.assertEqual(meta["session_id"], self.sid)
        self.assertTrue(meta["os"] and meta["arch"] and meta["grok_version"])
        self.assertEqual(meta["memtrace_files"], sum(n.startswith("memtrace/") for n in files))
        return files

    def test_local_valid_archive_with_metadata_and_rotated_memory_files(self):
        memory = self.app / "memtrace"
        memory.mkdir()
        for name in ("180-222.jsonl", "180-222.jsonl.1", "180-222-jemalloc-3.txt", "unrelated.txt"):
            (memory / name).write_text(name)
        (self.folder / "export_metadata.json").write_text("stale")
        self.config.write_text('[endpoints]\ntrace_upload_credentials = "dummy-private"\n')
        data = self.run_trace("--local")
        self.assertEqual(data, dict(status="exported", session_id=self.sid, local_path=str(self.default)))
        files = self.read_bundle(self.default.read_bytes())
        self.assertEqual({n for n in files if n.startswith("memtrace/")},
                         {"memtrace/180-222.jsonl", "memtrace/180-222.jsonl.1", "memtrace/180-222-jemalloc-3.txt"})
        self.assertTrue(json.loads(files["trace_config.json"])["has_inline_credentials"])
        self.assertFalse(self.srv.calls)
        if os.name == "posix":
            self.assertEqual(self.default.stat().st_mode & 0o777, 0o600)

    def test_disabled_unconfigured_and_custom_destinations_stay_local(self):
        self.env["DISABLE_TELEMETRY"] = "1"
        self.assertEqual(self.run_trace()["fallback_reason"], "trace_upload_disabled")
        del self.env["DISABLE_TELEMETRY"]
        del self.env["GROK_DEPLOYMENT_KEY"]
        self.assertEqual(self.run_trace()["fallback_reason"], "no_credentials")
        self.env["GROK_TRACE_UPLOAD_BUCKET"] = "gs://dummy-private"
        data = self.run_trace("-o", "out/pack.tgz")
        self.assertEqual(data["fallback_reason"], "custom_trace_destination_unavailable")
        self.read_bundle((self.home / "out/pack.tgz").read_bytes())
        self.assertFalse(self.srv.calls)

    def test_proxy_upload_confirms_storage_receipt_and_scoped_policy(self):
        self.config.write_text("[telemetry]\ntrace_upload = true\n")
        del self.env["GROK_TELEMETRY_TRACE_UPLOAD"]
        data = self.run_trace()
        key = self.sid + "/trace_export.tar.gz"
        self.assertEqual(data, dict(status="uploaded", url="gs://isolated/" + key, session_id=self.sid))
        self.assertFalse(self.default.exists())
        self.assertEqual([(method, path) for method, path, _, _ in self.srv.calls],
                         [("GET", "/v1/user"), ("POST", "/v1/storage")])
        for _, _, headers, _ in self.srv.calls:
            self.assertEqual(headers["Authorization"], "Bearer fake-deployment")
        _, _, headers, content = self.srv.calls[-1]
        self.assertEqual((headers["Content-Type"], headers["X-Storage-Path"]), ("application/gzip", key))
        files = self.read_bundle(content)
        self.assertTrue(json.loads(files["trace_config.json"])["trace_upload_enabled"])

    def test_no_retention_no_upload_or_redirect_to_model(self):
        for fields in (dict(codingDataRetentionOptOut=True), dict(teamBlockedReasons=["BLOCKED_REASON_NO_LOGS"])):
            self.srv.user = dict(userId="sample", codingDataRetentionOptOut=False) | fields
            data = self.run_trace()
            self.assertEqual((data["status"], data["fallback_reason"]), ("exported", "retention_disabled"))
            self.assertTrue(self.default.is_file())
        self.config.write_text('[endpoints]\ntrace_upload_url = "https://example.invalid"\n')
        self.assertEqual(self.run_trace()["fallback_reason"], "custom_trace_destination_unavailable")
        self.assertEqual([call[0] for call in self.srv.calls], ["GET", "GET"])

    def test_upload_failure_and_mismatched_receipt_are_never_success(self):
        for code, overrides in ((500, {}), (200, {"path": "unrelated"}), (200, {"size": 1})):
            self.srv.overrides = overrides
            self.srv.status = code
            data = self.run_trace(status=1)
            self.assertEqual(data["status"], "failed")
            self.assertNotIn("url", data)
            self.read_bundle(Path(data["local_path"]).read_bytes())

    def test_invalid_ids_ambiguous_lookup_and_unreadable_config(self):
        for sid in (".", "../any", ".hidden", "unknown"):
            self.run_trace("--local", sid=sid, status=1)
        self.config.write_text("[broken")
        self.run_trace("--local", status=1)
        self.config.unlink()
        (self.app / "sessions/other" / self.sid).mkdir(parents=True)
        self.run_trace("--local", status=1)
        self.assertFalse(self.default.exists() or self.srv.calls)

    @unittest.skipUnless(os.name == "posix", "requires symbolic links")
    def test_input_links_are_excluded_and_output_links_are_rejected(self):
        target = self.home / "sensitive"
        target.write_text("dummy-private")
        (self.folder / "link").symlink_to(target)
        (self.folder / "loop").symlink_to(self.folder)
        self.run_trace("--local")
        self.assertNotIn("link", self.read_bundle(self.default.read_bytes()))
        self.default.unlink()
        self.default.symlink_to(target)
        self.run_trace("--local", status=1)
        self.assertEqual(target.read_text(), "dummy-private")
        self.assertTrue(self.default.is_symlink())

    def test_output_cannot_overwrite_session_inputs_or_be_reimported(self):
        updates = self.folder / "updates.jsonl"
        before = updates.read_bytes()
        self.run_trace("--local", "-o", str(updates), status=1)
        self.assertEqual(updates.read_bytes(), before)
        nested = self.folder / "nested/export.tgz"
        self.run_trace("--local", "-o", str(nested), status=1)
        self.assertFalse(nested.exists())
        if os.name == "posix":
            alias = self.home / "alias"
            alias.symlink_to(self.folder)
            self.run_trace("--local", "-o", str(alias / "nested/export.tgz"), status=1)
            self.assertFalse(nested.exists())
        self.assertFalse(self.srv.calls)
