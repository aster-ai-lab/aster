"""Check the embedded K updater using only throwaway copies of the K pair."""
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import unittest

import cli_archive
import replay
from toolchain import EXE, sha


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires a native K pair")
class Update(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True)
        cls.shared = Path(cls.enterClassContext(tempfile.TemporaryDirectory(prefix="release 测试 "))).resolve()
        cls.env = replay.test_environment(cls.shared, 0)
        cls.names = ("aster" + EXE, "aster-acp" + EXE)
        cli = cls.source / cls.names[0]
        cls.stamp = subprocess.check_output([cli, "--build-id"], env=cls.env, timeout=30).decode().strip()
        cls.version = subprocess.check_output([cli, "--version"], env=cls.env, timeout=30).decode().split()[1]
        cls.target, = [k for k, value in cli_archive.TARGETS.items() if cls.stamp.endswith(":" + value)]
        cls.platform = {"darwin-arm64": "macos", "darwin-x64": "macos",
                        "win32-x64": "windows", "win32-arm64": "windows", "linux-arm64": "linux-arm64",
                        "linux-x64": "linux", "linux-x64-musl": "linux-musl", "linux-arm64-musl": "linux-musl-arm64"}[cls.target]
        cls.suffix = ".zip" if EXE else ".tar.gz"
        cls.hashes = {name: sha(cls.source / name) for name in cls.names}
        cls.archive = cls.shared / ("package" + cls.suffix)
        cli_archive.write(cls.archive, cls.target, cls.source, cls.stamp, cls.hashes)
        cls.digest = sha(cls.archive)

    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="isolated 更新 "))).resolve()
        self.release = self.home / "channel"
        self.release.mkdir()
        self.bin = self.home / "private bin"
        self.bin.mkdir()
        self.installed = self.bin / self.names[0]
        self.agent = self.bin / self.names[1]
        shutil.copy2(self.source / self.names[0], self.installed)
        self.agent.write_bytes(b"previous companion")
        self.env = replay.test_environment(self.home, 0)
        self.env["ASTER_RELEASE_BASE"] = str(self.release)
        self.point(self.version, self.digest)

    def point(self, version, digest):
        tag = "aster-cli-v" + version
        key = tag + "-" + self.platform + self.suffix
        self.payload = self.release / key
        self.manifest = dict(version=version, tag=tag, assets={self.platform: dict(name=key, sha256=digest)})
        (self.release / "latest.json").write_text(json.dumps(self.manifest))
        if not self.payload.exists():
            os.link(self.archive, self.payload)

    def update(self, *flags, status=0):
        result = subprocess.run([self.installed, "update", *flags], cwd=self.home, env=self.env, timeout=120,
                                stdin=subprocess.DEVNULL, capture_output=True)
        self.assertEqual(result.returncode, status, (flags, result.stdout, result.stderr))
        return result.stdout if not status else result.stderr

    def unchanged(self):
        self.assertEqual(self.agent.read_bytes(), b"previous companion")
        self.assertEqual(sha(self.installed), self.hashes[self.names[0]])
        self.assertFalse(list(self.bin.glob(".aster-install.*")))

    def test_check_reports_current_or_newer_without_installing(self):
        info = json.loads(self.update("--check", "--json"))
        self.assertEqual(info["latestVersion"], self.version)
        self.assertTrue(info["currentVersion"].startswith(self.version))
        self.assertFalse(info["updateAvailable"] or info["autoUpdate"])
        self.assertIn(b"pair is current", self.update())
        self.point("999.1.2", self.digest)
        self.assertTrue(json.loads(self.update("--check", "--json"))["updateAvailable"])
        self.assertIn(b"updateAvailable=true", self.update("--check", "--version=v999.1.2"))
        self.assertIn(b"does not match", self.update("--check", "--version", self.version, status=1))
        self.unchanged()

    def test_channel_identity_duplicate_options_and_foreign_urls(self):
        self.update("--check", "--check", status=2)
        self.update("--version", "1.2.3-k.1", status=1)
        for flag in ["--alpha", "--enterprise", "--auto"]:
            self.update(flag, status=1)
        for key, bad in [("tag", "aster-cli-v1.0.0-rc.0"), ("assets", {}), ("version", "1.0.0-beta.1")]:
            (self.release / "latest.json").write_text(json.dumps(self.manifest | {key: bad}))
            self.update("--check", "--json", status=1)
        self.env["ASTER_RELEASE_BASE"] = "https://invalid.example/"
        self.assertIn(b"does not download", self.update("--check", status=1))
        self.unchanged()

    def test_forced_reinstall_verifies_a_real_pair_and_preserves_neighbor_files(self):
        other = self.bin / "embedding/owned.txt"
        other.parent.mkdir()
        other.write_bytes(b"keep")
        original = sha(self.installed)
        self.assertIn(b"Installed Aster CLI pair", self.update("--stable", "--force-reinstall"))
        self.assertEqual(sha(self.installed), original)
        self.assertEqual(sha(self.agent), self.hashes[self.names[1]])
        for name, expected in cli_archive.EMBEDDING.items():
            self.assertEqual(sha(self.bin / name), expected)
        self.assertEqual(other.read_bytes(), b"keep")
        for program in (self.installed, self.agent):
            stamp = subprocess.check_output([program, "--build-id"], env=self.env, timeout=30)
            self.assertEqual(stamp.decode().strip(), self.stamp)
        self.assertFalse((self.bin / ".aster-install.lock").exists())

    def test_bad_digest_or_held_installer_lock_keeps_the_installed_pair(self):
        self.point(self.version, "0" * 64)
        self.assertIn(b"checksum mismatch", self.update("--force-reinstall", status=1))
        self.unchanged()
        self.point(self.version, self.digest)
        guard = self.bin / ".aster-install.lock"
        guard.mkdir()
        self.assertIn(b"another pair installation", self.update("--force-reinstall", status=1))
        guard.rmdir()
        self.unchanged()

    @unittest.skipUnless(os.name == "posix", "tar release format")
    def test_modified_distribution_members_with_matching_outer_digest_are_rejected(self):
        metadata = cli_archive.metadata(self.target, self.stamp, self.hashes)
        files = {name: (self.source / name).read_bytes() for name in (*self.names, *cli_archive.EMBEDDING)}
        files.update(metadata)
        invalid = b"invalid Aster CLI pair archive"
        wrong_stamp = self.stamp.replace(self.stamp.split(":")[1], "0"*40).encode() + b"\n"
        cases = [("checksum", {"SHA256SUMS": b"wrong\n"}, b"paired binary checksum mismatch"),
                 ("identity", {"BUILD_ID": wrong_stamp}, b"source identity mismatch"),
                 ("model", {"embedding/potion-code-16M-v2.config.json": b"{}"}, invalid),
                 ("extra", {"../wrong": b"invalid"}, invalid),
                 ("mode", {}, invalid)]
        prior = os.environ.get("ASTER_K_PREVIOUS_PAIR")
        if prior:
            other = Path(prior) / self.names[1]
            self.assertNotEqual(sha(other), self.hashes[self.names[1]])
            different = {self.names[1]: other.read_bytes()} | cli_archive.metadata(
                self.target, self.stamp, self.hashes | {self.names[1]: sha(other)})
            cases.append(("different companion", different, b"source identity mismatch"))
        for label, changed, expected in cases:
            with self.subTest(reason=label):
                self.payload.unlink()
                with tarfile.open(self.payload, "w:gz", format=tarfile.USTAR_FORMAT, compresslevel=1) as package:
                    for name, data in (files | changed).items():
                        entry = tarfile.TarInfo(name)
                        entry.mode = 0o755 if name in self.names else 0o644
                        if label == "mode" and name == self.names[0]:
                            entry.mode = 0o644
                        entry.size = len(data)
                        package.addfile(entry, io.BytesIO(data))
                self.point(self.version, sha(self.payload))
                self.assertIn(expected, self.update("--force-reinstall", status=1))
                self.unchanged()
                self.assertFalse((self.bin / "wrong").exists())

    @unittest.skipUnless(os.name == "posix", "symlink contract")
    def test_invalid_destination_never_replaces_a_foreign_file(self):
        foreign = self.home / "foreign"
        foreign.mkdir()
        (self.bin / "embedding").symlink_to(foreign, target_is_directory=True)
        self.update("--force-reinstall", status=1)
        self.assertEqual(list(foreign.iterdir()), [])
        self.unchanged()


if __name__ == "__main__":
    unittest.main()
