"""Exercise static TLS input and cache checks without compiling or downloading."""
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import static_tls as tls


class StaticTls(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.path = Path(temp.name)
        self.enterContext(patch.object(tls, "STORE", self.path))
        self.inputs = {"target": "linux-arm64-musl", "flags": ["no-shared"]}
        self.builds = 0

    def build(self, scratch, dest):
        self.builds += 1
        (dest/"libssl.a").write_bytes(b"synthetic")
        (dest/"include").mkdir()
        (dest/"include"/"ssl.h").write_bytes(b"header")

    def cached(self):
        return tls.cached("test", self.inputs, self.build)

    def test_only_musl_uses_static_runtime_and_license(self):
        self.assertEqual(set(tls.SPEC["openssl"]["static"]), {"linux-x64-musl", "linux-arm64-musl"})
        klang = tls.SPEC["klang-runtime"]
        tls.pinned(tls.ROOT / klang["patch"], klang["patch_sha256"])
        for name, digest in klang["notices"].items():
            tls.pinned(tls.ROOT/name, digest)
        ssl = tls.SPEC["openssl"]
        tls.pinned(tls.ROOT/ssl["notice"], ssl["notice_sha256"])
        for host in (*ssl["system"], "win32-x64", "win32-arm64"):
            original = self.path/"unchanged"
            self.assertEqual(tls.compiler_for(original, host), original)

    def test_mismatched_architecture_never_invokes_compiler(self):
        for target, triple in (("linux-arm64-musl", "x86_64-linux-musl"),
                               ("linux-x64-musl", "aarch64-linux-musl"),
                               ("linux-x64-musl", "x86_64-linux-gnu"),
                               ("linux-arm64", "aarch64-linux-musl")):
            with self.subTest(target=target, triple=triple), self.assertRaisesRegex(ValueError, "static TLS"):
                tls.libraries(target, triple)

    def test_pinned_refuses_missing_changed_and_linked_sources(self):
        src = self.path/"upstream"
        src.write_bytes(b"locked")
        expected = tls.sha(src)
        alias = self.path/"alias"
        alias.symlink_to(src)
        with self.assertRaises(ValueError):
            tls.pinned(alias, expected)
        src.write_bytes(b"changed")
        with self.assertRaises(ValueError):
            tls.pinned(src, expected)
        src.unlink()
        with self.assertRaises(ValueError):
            tls.pinned(src, expected)

    def test_cached_changes_input_key_and_validates_files_on_reuse(self):
        original = self.cached()
        self.assertEqual(self.cached(), original)
        self.assertEqual(self.builds, 1)
        self.inputs["flags"].append("no-dso")
        self.assertNotEqual(self.cached(), original)
        self.assertEqual(self.builds, 2)
        for rel in ("libssl.a", "include/ssl.h", "extra.a"):
            p = self.cached()/rel
            old = p.read_bytes() if p.exists() else None
            p.write_bytes(b"changed")
            with self.assertRaisesRegex(ValueError, "build receipt"):
                self.cached()
            if old is None:
                p.unlink()
            else:
                p.write_bytes(old)
        self.assertEqual(self.builds, 2)

    def test_linked_or_changed_receipts_are_refused(self):
        path = self.cached()/"build.json"
        saved = self.path/"receipt"
        path.rename(saved)
        path.symlink_to(saved)
        with self.assertRaises(ValueError):
            self.cached()
        path.unlink()
        manifest = json.loads(saved.read_text())
        manifest["inputs"]["target"] = "linux-x64-musl"
        path.write_text(json.dumps(manifest))
        with self.assertRaises(ValueError):
            self.cached()

    def test_cache_symlinks_are_refused_even_if_bytes_match(self):
        root = self.cached()
        saved = self.path/"copy.a"
        (root/"libssl.a").rename(saved)
        (root/"libssl.a").symlink_to(saved)
        with self.assertRaisesRegex(ValueError, "Symlink"):
            self.cached()

    def test_failed_compilation_is_never_cached(self):
        def fail(scratch, output):
            (output/"libssl.a").write_bytes(b"incomplete")
            raise RuntimeError("aborted")
        with self.assertRaisesRegex(RuntimeError, "aborted"):
            tls.cached("test", self.inputs, fail)
        self.assertFalse(list(self.path.iterdir()))
        self.assertTrue((self.cached()/"build.json").is_file())
