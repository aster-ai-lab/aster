"""Hermetic archive admission tests for scripts/kact/ktui_source.py."""
import hashlib
import io
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest.mock import patch

import ktui_source as source


class SourceTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name) / "K 终端"
        self.root.mkdir()
        self.cache = self.root / source.ARCHIVE
        store = patch.object(source, "STORE", self.root)
        store.start()
        self.addCleanup(store.stop)

    def archive(self, extra=(), omitted=()):
        with tarfile.open(self.cache, mode="w:gz") as archive:
            for name in sorted(source.REQUIRED.difference(omitted).union(extra)):
                file = tarfile.TarInfo(source.NAME + "/" + name)
                content = name.encode("utf-8")
                file.size = len(content)
                archive.addfile(file, io.BytesIO(content))
        digest = patch.object(source, "SHA256", hashlib.sha256(self.cache.read_bytes()).hexdigest())
        digest.start()
        self.addCleanup(digest.stop)

    def test_checksum_before_extraction(self):
        self.cache.write_bytes(b"unexpected")
        with self.assertRaises(ValueError):
            source.install_ktui()
        self.assertEqual(list(self.root.iterdir()), [self.cache])

    def test_rewrap_and_unverified_changes(self):
        self.archive(extra=["src/presentation/widget.k", "bin/ktui-demo2"])
        dest = source.install_ktui()
        self.assertEqual(source.install_ktui(), dest)
        self.assertFalse((dest / "bin").exists())
        self.assertTrue((dest / "src/presentation/widget.k").is_file())
        self.assertTrue((dest / "UNICODE-LICENSE.txt").is_file())
        (dest / "src/infrastructure/native.c").write_bytes(b"changed")
        with self.assertRaises(ValueError):
            source.install_ktui()

    def test_missing_licence(self):
        self.archive(omitted=["RATATUI-LICENSE.txt"])
        with self.assertRaises(ValueError):
            source.install_ktui()

    def test_name_must_stay_in_package(self):
        self.archive(extra=["src/../../escaped"])
        with self.assertRaises(ValueError):
            source.install_ktui()
        self.assertFalse((self.root / "escaped").exists())
