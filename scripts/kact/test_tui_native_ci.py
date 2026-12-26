"""Contract checks for the read-only native workflow."""
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import tui_native_ci as ci


class NativeCI(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.target = "linux-arm64"
        self.commit = "1" * 40
        self.digest = "a" * 64

    def test_foreign_build_rejected_before_compilation(self):
        with patch.object(ci, "TARGET", "linux-x64"):
            for target in ("linux-arm64-musl", "linux-arm64", "win32-x64"):
                with self.assertRaisesRegex(ValueError, "native OS"):
                    ci.build(target, self.root / target)

    def test_collector_requires_exact_inventory(self):
        with patch.object(ci, "revision", return_value=self.commit), \
                patch.object(ci, "source_identity", return_value=({}, self.digest)):
            for t in ci.tui_matrix.REQUIRED[:-1]:
                (self.root / ("k-native-" + t)).mkdir()
            for extra in (False, True):
                if extra:
                    (self.root / ("k-native-" + ci.tui_matrix.REQUIRED[-1])).mkdir()
                    (self.root / "unlisted").mkdir()
                with self.assertRaisesRegex(ValueError, "exactly one"):
                    ci.collect(self.root, self.root / "out")

    def packet(self, target):
        folder = self.root / target
        folder.mkdir()
        for name in ci.inventory(target) - {"build.json"}:
            (folder / name).write_bytes(b"test")
        ci.dump(folder / "cli-input.json", dict(version=f"{ci.VERSION} ({self.commit[:12]})"))
        info = dict(schema="aster.k.native-build.v1", commit=self.commit, target=target,
                    k_digest=self.digest, release_eligible=False, acp_bytes=1,
                    files={p.name: ci.sha(p) for p in folder.iterdir()})
        ci.dump(folder / "build.json", info)
        return folder

    def test_rejects_changed_content_revision_or_inventory(self):
        folder = self.packet(self.target)
        ci.validate(self.target, folder, self.commit, self.digest)
        for commit, digest in (("2" * 40, self.digest), (self.commit, "b" * 64)):
            with self.assertRaisesRegex(ValueError, "revision"):
                ci.validate(self.target, folder, commit, digest)
        (folder / "native.json").write_bytes(b"altered")
        with self.assertRaisesRegex(ValueError, "bytes"):
            ci.validate(self.target, folder, self.commit, self.digest)
        (folder / "native.json").unlink()
        with self.assertRaisesRegex(ValueError, "inventory"):
            ci.validate(self.target, folder, self.commit, self.digest)

    def test_standalone_required_exactly_for_acp_platforms(self):
        self.assertEqual(set(ci.STANDALONE), set(ci.tui_matrix.REQUIRED) - {self.target})
        for target in ci.STANDALONE:
            folder = self.packet(target)
            (folder / ci.acp_name(target)).unlink()
            with self.assertRaisesRegex(ValueError, "inventory"):
                ci.validate(target, folder, self.commit, self.digest)

    def test_musl_must_launch_both_pair_and_standalone(self):
        with patch.object(ci.subprocess, "run") as run:
            ci.platform_checks("linux-arm64-musl", self.root, self.root / "acp")
        self.assertEqual(run.call_count, 2)
        self.assertEqual([call.args[0][1].name for call in run.call_args_list], ["cli_musl.py", "acp_musl.py"])
        for call in run.call_args_list:
            self.assertTrue(call.kwargs["check"])
            self.assertIn("aarch64", call.args[0])
            self.assertNotIn("--no-launch", call.args[0])

    def test_linux_glibc_ceiling_for_both_executables(self):
        with patch.object(ci.subprocess, "run") as run:
            ci.platform_checks("linux-x64", self.root, None)
        self.assertEqual(run.call_args.args[0][2:],
                         ["--max", "2.31", self.root / "aster", self.root / "aster-acp"])


if __name__ == "__main__":
    unittest.main()
