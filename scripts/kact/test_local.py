"""Exercise local pair selection without accessing an installed client."""
import hashlib
import json
import shutil
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import local
from cli_pair import PairInputs
from cli_archive import TARGETS


class LocalPair(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory())) / "本地 client"
        self.enterContext(patch.object(local, "ROOT", root))
        self.inputs = PairInputs(local.TARGET, TARGETS[local.TARGET], "k", (), "a" * 40)
        self.pair = root / "target/k-local" / local.TARGET / self.inputs.digest
        self.folder = self.pair / "bin"
        self.folder.mkdir(parents=True)
        manifest = self.pair / "cli-input.json"
        manifest.write_bytes(b"{}")
        self.enterContext(patch.object(local, "prepare", side_effect=self.prepare))
        self.enterContext(patch.object(local, "checked_assets", return_value=[]))
        self.enterContext(patch("stage_cli.checked_notice"))
        self.probe = self.enterContext(patch.object(local, "output", return_value=self.inputs.stamp()))
        receipt = dict(schema="aster.k.cli-pair.v1", agent="K", target=local.TARGET,
                       build_id=self.inputs.stamp(), input_manifest_sha256=local.sha(manifest))
        for key, name in zip(("aster", "acp"), local.binaries(local.TARGET), strict=True):
            binary = self.folder / name
            binary.write_bytes(key.encode())
            receipt[key] = dict(sha256=hashlib.sha256(key.encode()).hexdigest())
        (self.pair / "pair.json").write_text(json.dumps(receipt), encoding="utf-8")

    def prepare(self, temp):
        (temp / "cli-input.json").write_bytes(b"{}")
        return self.inputs

    def test_keeps_the_pair_together(self):
        self.assertEqual(local.local_pair(), self.folder)
        self.assertEqual((self.folder / "BUILD_ID").read_text().strip(), self.inputs.stamp())
        self.assertEqual(self.probe.call_count, 2)

    def test_changed_acp_is_not_executed(self):
        (self.folder / local.binaries(local.TARGET)[1]).write_bytes(b"other")
        with self.assertRaises(ValueError):
            local.local_pair()
        self.probe.assert_not_called()

    def test_mixed_pair_rejected(self):
        self.probe.side_effect = [self.inputs.stamp(), "different"]
        with self.assertRaises(ValueError):
            local.local_pair()

    def test_publishes_only_a_complete_pair(self):
        frozen = self.pair.rename(self.pair.parent / "fixture")

        def compile_pair(staging, *_, prepared):
            self.assertIs(prepared, self.inputs)
            self.assertFalse(self.pair.exists())
            shutil.copytree(frozen, staging, dirs_exist_ok=True)
            self.assertFalse(self.pair.exists())

        with patch.object(local, "build_pair", side_effect=compile_pair):
            self.assertEqual(local.local_pair(), self.folder)
        self.assertTrue((self.folder / "SHA256SUMS").is_file())
        self.assertEqual(local.read(self.pair / "pair.json")["acp"]["path"],
                         str(self.folder / local.binaries(local.TARGET)[1]))

    def test_checks_the_concurrent_winner(self):
        frozen = self.pair.rename(self.pair.parent / "fixture")

        def compile_pair(staging, *_, prepared):
            self.assertIs(prepared, self.inputs)
            shutil.copytree(frozen, staging, dirs_exist_ok=True)
            frozen.rename(self.pair)
            (self.folder / local.binaries(local.TARGET)[1]).write_bytes(b"other")

        with patch.object(local, "build_pair", side_effect=compile_pair):
            with self.assertRaisesRegex(ValueError, "Changed CLI executable"):
                local.local_pair()


class ProductionEntryPoints(unittest.TestCase):
    def test_parent_launch_and_release_routes_are_explicit(self):
        recipes = (local.ROOT / "justfile").read_text(encoding="utf-8")
        for name, action in [("build", "build"), ("desktop", "desktop"), ("towork", "work"),
                             ("build-desktop", "desktop --build-only"), ("build-towork", "work --build-only")]:
            with self.subTest(name=name):
                body = recipes.split("\n" + name + ":\n", 1)[1].split("\n\n", 1)[0]
                self.assertIn("scripts/kact/local.py " + action, body)
                self.assertNotIn("cargo build", body)
                self.assertNotIn("build-studio", body)
        release = recipes.split("\nbuild-desktop-release:\n", 1)[1].split("\n\n", 1)[0]
        self.assertIn("build-desktop-macos.sh", release)
        self.assertNotIn("build-studio-release", release)
