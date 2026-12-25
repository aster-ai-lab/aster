"""Standalone K release boundaries, without invoking a foreign executable."""
import tempfile
import unittest
from pathlib import Path

from release_acp import native_target, verify_binary
from toolchain import engine_version, ROOT


class StandaloneRelease(unittest.TestCase):
    def test_platform_requires_matching_native_host(self):
        for suffix, host, target in (
            ("macos", "darwin-arm64", "darwin-arm64"),
            ("windows", "win32-x64", "win32-x64"),
            ("linux", "linux-x64", "linux-x64"),
            ("linux-musl", "linux-x64", "linux-x64-musl"),
            ("linux-musl-arm64", "linux-arm64", "linux-arm64-musl"),
        ):
            self.assertEqual(native_target(suffix, host), target)
            with self.assertRaises(ValueError):
                native_target(suffix, "darwin-x64")
        with self.assertRaises(ValueError):
            native_target("linux-arm64", "linux-arm64")

    def test_version_is_bound_to_frozen_k_project(self):
        with tempfile.TemporaryDirectory(prefix="K 版本 ") as tmp:
            lock = Path(tmp) / "k.lock"
            raw = (ROOT / "k/k.lock").read_text()
            record = raw.splitlines()[1]
            self.assertEqual(engine_version(), record.split("\t")[3])
            for invalid in ("", raw.replace("aster_acp", "other"), raw + record + "\n",
                            raw.replace("\t" + engine_version() + "\t", "\tbad\t")):
                lock.write_text(invalid)
                with self.assertRaises(ValueError):
                    engine_version(lock)

    def test_no_development_reference_or_mixed_source_can_ship(self):
        digest = "a" * 64
        stamp = f"aster-k-acp-v1:{digest}:linux-x64"
        for override in (dict(build_id="aster-cli-pair-v1:" + "0" * 40),
                         dict(build_id=stamp.replace("-acp-", "-candidate-")),
                         dict(build_id=stamp.replace("linux-x64", "linux-arm64")),
                         dict(build_id=stamp.replace(digest, "b" * 64)),
                         dict(bundled_embedding=False)):
            info = dict(build_id=stamp, bundled_embedding=True) | override
            with self.assertRaisesRegex(ValueError, "provenance"):
                verify_binary(Path("unused"), info, "linux-x64", digest)
