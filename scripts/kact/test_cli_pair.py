"""Check compilation routes without needing third-party cross SDKs."""
import unittest

import cli_archive
import cli_pair
import cross
from toolchain import SPEC


class CliRoutes(unittest.TestCase):
    def test_supported_targets(self):
        release = set(SPEC["products"]["aster-cli"]["targets"])
        self.assertEqual(set(cli_archive.TARGETS), release | {"darwin-x64", "win32-arm64"})
        self.assertTrue(set(cross.TRIPLES) <= set(cli_archive.TARGETS))
        for platform in cli_archive.TARGETS:
            cmd = cli_pair.cargo_command(platform, "release-dist", host=platform)
            self.assertEqual(cmd[:2], ["cargo", "build"])
            self.assertNotIn("--target", cmd)
            self.assertEqual(cmd[cmd.index("--profile")+1], "release-dist")
            self.assertEqual(cmd[cmd.index("--bin")+1], "aster")
            self.assertNotIn("aster-acp", cmd)
            self.assertIn("--locked", cmd)

    def test_cross_target_and_abi(self):
        for target, triple in cli_archive.TARGETS.items():
            if target == "darwin-arm64":
                continue
            cmd = cli_pair.cargo_command(target, "release-dist", host="darwin-arm64")
            selected = cmd[cmd.index("--target")+1]
            if target.startswith("linux-"):
                self.assertEqual(cmd[1], "zigbuild")
                self.assertEqual(selected, triple if target.endswith("-musl") else triple + ".2.31")
                self.assertEqual(".2.31" in cross.TRIPLES[target], ".2.31" in selected)
            else:
                self.assertEqual(selected, triple)
                if target.startswith("win32-"):
                    self.assertEqual(cmd[1:3], ["xwin", "build"])
                    self.assertEqual(cmd[cmd.index("--xwin-arch")+1], triple.split("-")[0])

    def test_unsupported_host(self):
        with self.assertRaises(ValueError):
            cli_pair.cargo_command("darwin-arm64", "release-dist", host="linux-x64")
        with self.assertRaises(KeyError):
            cli_pair.cargo_command("other", "dev", host="linux-x64")


if __name__ == "__main__":
    unittest.main()


class PairFingerprint(unittest.TestCase):
    def test_git_framing_orders_and_deduplicates_paths(self):
        import subprocess
        import tempfile
        from pathlib import Path
        from unittest.mock import patch

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "本 地").write_bytes(b"\xff\x00")
            (root / "empty").touch()
            frame = b"empty\0" + bytes(8) + "本 地\0".encode() + b"\x02" + bytes(7) + b"\xff\x00"
            expected = subprocess.check_output(["git", "hash-object", "--stdin"], input=frame).decode().strip()
            with patch.object(cli_pair, "ROOT", root):
                self.assertEqual(cli_pair.fingerprint(["本 地", "empty", "本 地"]), expected)
                (root / "empty").write_bytes(b"x")
                self.assertNotEqual(cli_pair.fingerprint(["empty", "本 地"]), expected)

    def test_local_inputs_cannot_be_reused_for_external_assets(self):
        import tempfile
        from pathlib import Path

        host = cli_pair.TARGET
        inputs = cli_pair.PairInputs(host, cli_archive.TARGETS[host], "k", (), "a" * 40)
        with tempfile.TemporaryDirectory() as tmp, self.assertRaisesRegex(ValueError, "Prepared CLI inputs"):
            cli_pair.build_pair(Path(tmp), Path(tmp), "release-dist", distribution=True, prepared=inputs)
