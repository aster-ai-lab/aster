"""Verify local archive formats without pretending to run a foreign binary."""
from pathlib import Path
import tempfile
import unittest

from acp_readback import member
from cli_archive import TARGETS
from local_dist import targets
from stage_acp import pack
from stage_cli import name_for
from toolchain import TARGET


class LocalDist(unittest.TestCase):
    def test_matrix(self):
        self.assertEqual(set(targets("standard")), {f"{os}-{arch}" for os in ("darwin", "win32", "linux")
                                                   for arch in ("arm64", "x64")})
        self.assertEqual(set(targets("all")), set(TARGETS))
        self.assertEqual(targets("native"), [TARGET])
        self.assertEqual(targets("kylin-x64"), ["kylin-x64"])
        with self.assertRaises(ValueError):
            targets("../elsewhere")

    def test_archives(self):
        with tempfile.TemporaryDirectory(prefix="本地 packages ") as folder:
            root = Path(folder)
            names = set()
            for target in targets("all"):
                windows = target.startswith("win32-")
                binary = root / ("aster-acp.exe" if windows else "aster-acp")
                binary.write_bytes(target.encode())
                binary.chmod(0o700)
                path = pack(binary, target, root)
                for name in (path.name, name_for(target)):
                    self.assertTrue(name.endswith(".zip" if windows else ".tar.gz"))
                    self.assertNotIn(name, names)
                    names.add(name)
                self.assertEqual(member(path, binary.name, len(target)), target.encode())
                with self.assertRaises(ValueError):
                    member(path, binary.name, len(target)+1)
