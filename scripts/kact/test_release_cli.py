from pathlib import Path
import json
import tempfile
import unittest
from unittest.mock import patch

import pair_runtime
import release_cli
from release_cli import check_archive, native_target, release_receipt
from toolchain import sha


class ReleaseCli(unittest.TestCase):
    def test_native_targets(self):
        for platform, host, expected in (
            ("macos", "darwin-arm64", "darwin-arm64"),
            ("windows", "win32-x64", "win32-x64"),
            ("linux", "linux-x64", "linux-x64"),
            ("linux-arm64", "linux-arm64", "linux-arm64"),
            ("linux-musl", "linux-x64", "linux-x64-musl"),
            ("linux-musl-arm64", "linux-arm64", "linux-arm64-musl"),
        ):
            with self.subTest(platform=platform):
                self.assertEqual(native_target(platform, host), expected)
                with self.assertRaises(ValueError):
                    native_target(platform, "win32-x64" if host == "darwin-arm64" else "darwin-arm64")
        with self.assertRaises(ValueError):
            native_target("unknown")

    def test_release_build_uses_the_pure_pair_and_checks_its_revision(self):
        with tempfile.TemporaryDirectory() as tmp:
            pair = Path(tmp)
            (pair / "pair.json").write_text(json.dumps({"schema": "aster.k.tui-pair.v1"}), encoding="utf-8")
            with patch.object(release_cli.tui_pair, "candidate") as build, \
                    patch.object(release_cli, "source_identity", return_value=({}, "digest")), \
                    patch.object(release_cli.tui_matrix, "validate_pair", return_value=({}, "stale")):
                with self.assertRaisesRegex(ValueError, "Expected release-dist"):
                    release_cli.build_native("linux-x64", pair, "dev")
                build.assert_not_called()
                with self.assertRaisesRegex(ValueError, "Wrong CLI revision"):
                    release_cli.build_native("linux-x64", pair, "release-dist")
                build.assert_called_once_with(pair, "linux-x64")

    def test_foreign_archive_cannot_supply_native_evidence(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(pair_runtime, "TARGET", "darwin-arm64"):
            folder = Path(tmp)
            for name in ("aster.exe", "aster-acp.exe"):
                (folder / name).write_bytes(b"test-build")
            result = pair_runtime.runtime("win32-x64", folder, "test-build", distribution=True)
            self.assertEqual(result["probes"], {})
            self.assertFalse(result["runner"]["native"])
            self.assertEqual(result["runner"]["mode"], "native-required")
            (folder / "aster-acp.exe").write_bytes(b"wrong")
            with self.assertRaisesRegex(ValueError, "identity"):
                pair_runtime.runtime("win32-x64", folder, "test-build", distribution=True)

    def test_refuse_unqualified_receipts_before_opening_archive(self):
        with tempfile.TemporaryDirectory() as tmp:
            pair = Path(tmp)
            for agent, native in (("K", True), ("Rust", True), ("K", False), ("K", "true")):
                record = dict(schema="aster.k.cli-pair.v1", release_eligible=False,
                              agent=agent, target="linux-x64", profile="release-dist",
                              runtime=dict(runner=dict(native=native)))
                (pair / "pair.json").write_text(json.dumps(record), encoding="utf-8")
                with self.assertRaisesRegex(ValueError, "native K"):
                    check_archive("linux-x64", pair, pair / "missing")

    def test_release_receipt_binds_both_probes_to_target_and_build(self):
        stamp = "aster-cli-pair-v1:" + "a"*40 + ":x86_64-unknown-linux-musl"
        with tempfile.TemporaryDirectory(prefix="K 发布 ") as tmp:
            pair = Path(tmp)
            runner = dict(native=True, host="linux-x64", script=sha(pair_runtime.PROBE))
            probes = {n: {"build-id": stamp} for n in ("aster", "aster-acp")}
            record = dict(schema="aster.k.cli-pair.v1", release_eligible=False, agent="K",
                          profile="release-dist", target="linux-x64-musl", build_id=stamp,
                          runtime=dict(runner=runner, probes=probes),
                          aster=dict(sha256="1"*64), acp=dict(sha256="2"*64))

            def verify():
                (pair / "pair.json").write_text(json.dumps(record), encoding="utf-8")
                return release_receipt("linux-x64-musl", pair)

            self.assertEqual(verify(), (stamp, {"aster": "1"*64, "aster-acp": "2"*64}))
            for obj, key, changed in (
                (record, "schema", "other"), (record, "release_eligible", True),
                (record, "profile", "dev"), (runner, "host", "linux-arm64"),
                (runner, "script", "0"*64), (record["acp"], "sha256", ""),
                (probes["aster-acp"], "build-id", "old"), (record["runtime"], "probes", {}),
            ):
                with self.subTest(key=key):
                    original = obj[key]
                    obj[key] = changed
                    with self.assertRaises(ValueError):
                        verify()
                    obj[key] = original
