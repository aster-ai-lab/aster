from pathlib import Path
import tarfile
import tempfile
import unittest
import zipfile

from acp_readback import member
from stage_acp import pack


class Readback(unittest.TestCase):
    def test_roundtrip_and_length_guard(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for target,name in [("darwin-arm64","aster-acp"), ("win32-x64","aster-acp.exe")]:
                binary = root/name
                binary.write_bytes(b"probe")
                binary.chmod(0o755)
                archive = pack(binary, target, root)
                self.assertEqual(member(archive,name,5), b"probe")
                with self.assertRaises(ValueError):
                    member(archive,name,4)
                with self.assertRaises(ValueError):
                    member(archive,"different",5)

    def test_reject_link_and_extra_members(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            with tarfile.open(root/"test.tar.gz","w:gz") as archive:
                link = tarfile.TarInfo("aster-acp")
                link.type = tarfile.SYMTYPE
                link.linkname = "other"
                link.mode = 0o755
                archive.addfile(link)
            with self.assertRaises(ValueError):
                member(root/"test.tar.gz","aster-acp",0)
            with zipfile.ZipFile(root/"test.zip","w") as archive:
                archive.writestr("aster-acp.exe",b"test")
                archive.writestr("unexpected",b"")
            with self.assertRaises(ValueError):
                member(root/"test.zip","aster-acp.exe",4)
