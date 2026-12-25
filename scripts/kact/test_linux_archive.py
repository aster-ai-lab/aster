import os
from unittest import TestCase
from unittest.mock import patch

from linux_archive import archive_tools


class LinuxArchive(TestCase):
    def test_override_only_cross_linux_and_restore(self):
        with patch.dict(os.environ, {"AR": "ar"}, clear=True), patch("linux_archive.shutil.which", side_effect=lambda x, **kw: "/bin/"+x):
            for target, host in [("darwin-arm64","darwin-arm64"),("win32-x64","darwin-arm64"),
                                 ("linux-x64","linux-x64")]:
                with archive_tools(target, host):
                    self.assertEqual(os.environ.get("AR"), "ar")
            for target in ("linux-x64", "linux-arm64", "linux-x64-musl", "linux-arm64-musl"):
                with archive_tools(target, "darwin-arm64"):
                    self.assertIn("/opt/homebrew/opt/llvm/bin", os.environ["PATH"].split(os.pathsep))
                    self.assertEqual(os.environ["AR"], "/bin/llvm-ar")
                    self.assertEqual(os.environ["RANLIB"], "/bin/llvm-ranlib")
                self.assertEqual(os.environ["AR"], "ar")
                self.assertNotIn("RANLIB", os.environ)

    def test_no_silent_darwin_fallback(self):
        with patch("linux_archive.shutil.which", return_value=None):
            with self.assertRaisesRegex(RuntimeError, "llvm-ar"):
                with archive_tools("linux-arm64","darwin-arm64"):
                    self.fail("missing archiver")

    def test_musl_integer_aliases_are_target_scoped(self):
        for platform, arch in (("linux-x64-musl", "x86_64"), ("linux-arm64-musl", "aarch64")):
            keys = [f"{kind}_{arch}_unknown_linux_musl" for kind in ("CFLAGS", "CXXFLAGS")]
            with patch.dict(os.environ, {keys[0]: "-g"}, clear=True), patch("linux_archive.shutil.which", return_value="/bin/tool"):
                with archive_tools(platform, "darwin-arm64"):
                    for key in keys:
                        for width in (8, 16, 64):
                            self.assertIn(f"-Du_int{width}_t=uint{width}_t", os.environ[key].split())
                    self.assertIn("-g", os.environ[keys[0]].split())
                self.assertEqual(dict(os.environ), {keys[0]: "-g"})
