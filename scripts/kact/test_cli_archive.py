"""Hermetic archive contract regressions using tiny, explicitly test-only asset pins."""
import io
from pathlib import Path
import stat
import tarfile
import tempfile
import unittest
from unittest.mock import patch
import warnings
import zipfile

import cli_archive as arc
from toolchain import sha


class Archive(unittest.TestCase):
    def setUp(self):
        sandbox = tempfile.TemporaryDirectory()
        self.addCleanup(sandbox.cleanup)
        self.base = Path(sandbox.name)
        self.bin = self.base / "bin"
        self.bin.mkdir()
        self.pins = []
        for name in arc.ASSET_PINS:
            path = self.base/name
            path.write_bytes(b"fixture/" + name.encode())
            self.pins.append(path)
        assets = {"embedding/"+p.name:sha(p) for p in self.pins}
        self.enterContext(patch.object(arc, "EMBEDDING", assets))
        self.enterContext(patch.object(arc, "checked_assets", return_value=self.pins))

    def source(self, target):
        names = arc.binaries(target)
        for name in names:
            (self.bin/name).write_bytes((target+"/"+name).encode())
        stamp = f"aster-cli-pair-v1:{'b'*40}:{arc.TARGETS[target]}"
        pins = {name:sha(self.bin/name) for name in names}
        return stamp, pins

    def test_two_formats_reproduce_exactly_and_verify_extracted_assets(self):
        for target in arc.TARGETS:
            with self.subTest(target=target):
                stamp, pins = self.source(target)
                ext = ".zip" if target.startswith("win32") else ".tar.gz"
                first = self.base / (target+ext)
                second = self.base / ("another-"+target+ext)
                for path in (first, second):
                    arc.write(path, target, self.bin, stamp, pins)
                self.assertEqual(sha(first), sha(second))
                files = self.base / target
                info = arc.inspect(first, target, stamp, pins, files)
                self.assertEqual(len(info["members"]), 7)
                for name, member in info["members"].items():
                    self.assertEqual(sha(files/name), member["sha256"])
                self.assertEqual((files/"BUILD_ID").read_text(), stamp+"\n")
                self.assertEqual((files/"SHA256SUMS").read_text().splitlines(),
                                 [f"{pin}  {name}" for name,pin in pins.items()])

    def test_wrong_target_or_changed_binary_rejected(self):
        stamp, pins = self.source("linux-arm64")
        with self.assertRaisesRegex(ValueError, "identity"):
            arc.metadata("linux-x64", stamp, pins)
        (self.bin/"aster").write_bytes(b"different")
        with self.assertRaisesRegex(ValueError, "input"):
            arc.write(self.base/"bad.tar.gz", "linux-arm64", self.bin, stamp, pins)

    def test_incomplete_and_linked_tar(self):
        target = "linux-x64"
        stamp, pins = self.source(target)
        for i, member in enumerate([None, "extra", "../outside", "/absolute", "aster"]):
            path = self.base / f"{i}.tar.gz"
            with tarfile.open(path, "w:gz") as package:
                if member:
                    row = tarfile.TarInfo(member)
                    if member == "aster":
                        row.type = tarfile.SYMTYPE
                        row.linkname = "../outside"
                    else:
                        row.size = 1
                    package.addfile(row, io.BytesIO(b"x"))
            with self.assertRaises(ValueError):
                arc.inspect(path, target, stamp, pins)
        self.assertFalse((self.base/"outside").exists())

    def test_header_and_asset_corruption(self):
        target = "darwin-arm64"
        stamp, pins = self.source(target)
        path = self.base/"original.tar.gz"
        arc.write(path, target, self.bin, stamp, pins)
        for i, name in enumerate([*arc.META, *arc.EMBEDDING, *pins]):
            dest = self.base / f"{i}.tar.gz"
            with tarfile.open(path, "r:gz") as src, tarfile.open(dest, "w:gz") as dst:
                for member in src:
                    content = src.extractfile(member).read()
                    if member.name == name:
                        content = b"!" + content[1:]
                    dst.addfile(member, io.BytesIO(content))
            with self.assertRaises(ValueError):
                arc.inspect(dest, target, stamp, pins)

    def test_zip_cannot_hide_traversal_symlinks_or_duplicates(self):
        target = "win32-x64"
        stamp, pins = self.source(target)
        path = self.base / "original.zip"
        arc.write(path, target, self.bin, stamp, pins)
        for i, variant in enumerate(["traversal", "duplicate", "symlink", "corrupt"]):
            dest = self.base / f"{i}.zip"
            with warnings.catch_warnings(), zipfile.ZipFile(path) as src, zipfile.ZipFile(dest, "x") as dst:
                warnings.simplefilter("ignore", UserWarning)
                for member in src.infolist():
                    content = src.read(member)
                    if member.filename == "aster-acp.exe":
                        if variant == "traversal":
                            member.filename = "../outside"
                        elif variant == "duplicate":
                            member.filename, content = "aster.exe", src.read("aster.exe")
                        elif variant == "symlink":
                            member.external_attr = (stat.S_IFLNK | 0o755) << 16
                        else:
                            content = b"modified"
                    dst.writestr(member, content)
            with self.assertRaises(ValueError):
                arc.inspect(dest, target, stamp, pins)
