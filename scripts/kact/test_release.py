import json
import shutil
import tempfile
import unittest
from pathlib import Path

from release import compare, inventory
from toolchain import sha


class ProductInventory(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="kact 测试 ")
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name) / "staged"
        self.folder.mkdir()
        self.copy = Path(temp.name) / "readback"

    def asset(self, name):
        path = self.folder / name
        path.write_bytes(name.encode())
        return path

    def acp(self):
        sums = []
        for suffix in ("macos.tar.gz", "linux.tar.gz", "windows.zip",
                       "linux-musl.tar.gz", "linux-musl-arm64.tar.gz"):
            path = self.asset("aster-acp-v1.2.3-" + suffix)
            sums.append(f"{sha(path)}  ./{path.name}\n")
        (self.folder / "SHA256SUMS").write_text("".join(sums))
        return path

    def test_acp_independent_readback(self):
        path = self.acp()
        shutil.copytree(self.folder, self.copy)
        report = compare("aster-acp", "1.2.3", self.folder, self.copy)
        self.assertTrue(report["readback_checked"])
        self.assertFalse(report["release_eligible"])
        (self.copy / path.name).write_bytes(b"tampered")
        with self.assertRaisesRegex(ValueError, "checksum"):
            compare("aster-acp", "1.2.3", self.folder, self.copy)

    def test_self_comparison_rejected(self):
        self.acp()
        with self.assertRaisesRegex(ValueError, "independent"):
            compare("aster-acp", "1.2.3", self.folder, self.folder)

    def test_missing_and_unexpected(self):
        path = self.acp()
        extra = self.asset("latest.json")
        with self.assertRaisesRegex(ValueError, "Unexpected"):
            inventory("aster-acp", "1.2.3", self.folder)
        extra.unlink()
        path.unlink()
        with self.assertRaisesRegex(ValueError, "Missing"):
            inventory("aster-acp", "1.2.3", self.folder)

    def test_cli_alias_and_channel(self):
        manifest = dict(version="1.2.3", tag="aster-cli-v1.2.3", assets={})
        for suffix in ("macos", "linux", "linux-arm64", "windows", "linux-musl", "linux-musl-arm64"):
            path = self.asset("aster-cli-v1.2.3-" + suffix + (".zip" if suffix == "windows" else ".tar.gz"))
            manifest["assets"][suffix] = dict(name=path.name, sha256=sha(path))
        (self.folder / "latest.json").write_text(json.dumps(manifest, separators=(",", ":")))
        report = inventory("aster-cli", "1.2.3", self.folder)
        self.assertEqual(report["channel"], "aster-cli-stable/latest.json")
        self.asset("aster-cli-v1.2.3-kylin-x86_64.tar.gz")
        with self.assertRaisesRegex(ValueError, "Kylin"):
            inventory("aster-cli", "1.2.3", self.folder)

    def test_desktop_channel_archive_binding(self):
        archive = self.asset("Aster-darwin-aarch64-v1.2.3.zip")
        dmg = self.asset("Aster-1.2.3-macos-arm64.dmg")
        (self.folder / (dmg.name + ".sha256")).write_text(f"{sha(dmg)}  {dmg.name}\n")
        entry = dict(url="https://github.com/aster-ai-lab/aster/releases/download/desktop-stable/" + archive.name,
                     sha256=sha(archive), size=archive.stat().st_size)
        manifest = dict(product="aster", channel="stable", version="1.2.3", notes="test",
                        published_at="2026-12-22T00:00:00Z", platforms={"darwin-aarch64": entry})
        (self.folder / "desktop-latest.json").write_text(json.dumps(manifest))
        self.assertEqual(inventory("aster-desktop", "1.2.3", self.folder)["tag"], "v1.2.3")
        archive.write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "Desktop feed"):
            inventory("aster-desktop", "1.2.3", self.folder)


class StageChecks(unittest.TestCase):
    def test_missing_platforms(self):
        from stage_acp import stage
        with self.assertRaisesRegex(ValueError, "Missing ACP builds"):
            stage([])

    def test_stale_provenance(self):
        from stage_acp import stage
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            (directory / "build.json").write_text(json.dumps({
                "schema": "aster.k.transport.v1", "product": "aster-acp",
                "target": "linux-x64", "source_head": "0" * 40,
                "scope": "development", "release_eligible": False,
            }))
            with self.assertRaisesRegex(ValueError, "provenance"):
                stage([directory])
