import tempfile
from pathlib import Path
from unittest import TestCase
from unittest.mock import patch

import cli_matrix


class CliMatrix(TestCase):
    def test_reuse_must_be_current_release_dist_and_repackaged(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            existing = out/"existing"
            existing.mkdir()
            with patch.object(cli_matrix, "validate_pair") as check, patch.object(cli_matrix, "build_pair") as build:
                check.return_value = (dict(profile="release", target="linux-x64"), "pin", {})
                with self.assertRaises(ValueError):
                    cli_matrix.prepare("linux-x64", out, existing, "pin")
                check.return_value = (dict(profile="release-dist", target="linux-x64"), "wrong", {})
                with self.assertRaises(ValueError):
                    cli_matrix.prepare("linux-x64", out, existing, "pin")
                check.return_value = (dict(profile="release-dist", target="linux-x64"), "pin", {})
                with patch.object(cli_matrix, "package") as package:
                    cli_matrix.prepare("linux-x64", out, existing, "pin")
                    package.assert_called_once_with(existing, out/"archives"/"linux-x64")
                build.assert_not_called()

    def test_failed_target_keeps_other_results_without_staging(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)/"run"
            with patch.object(cli_matrix, "identity", return_value={"digest":"pin"}), \
                 patch.object(cli_matrix, "space"), patch.object(cli_matrix, "stage") as stage, patch("traceback.print_exc"), \
                 patch.object(cli_matrix, "prepare", side_effect=[ValueError("failed")] + [None] * 5) as build:
                with self.assertRaisesRegex(ValueError, "Incomplete"):
                    cli_matrix.run(out, None)
                self.assertEqual(build.call_count, 6)
                self.assertTrue((out/"matrix.json").is_file())
                stage.assert_not_called()

    def test_pinned_rg_is_target_scoped_and_restored_even_after_failure(self):
        import os
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {}, clear=True):
            pair = Path(tmp)
            fixture = pair/"fixture"
            fixture.write_bytes(b"local-test")
            os.environ["ASTER_K_RG_LINUX_X64"] = str(fixture)
            key = "GROK_TOOLS_BUNDLE_RG_PATH"
            for target in ("linux-arm64", "linux-arm64-musl", "win32-x64", "darwin-arm64"):
                with cli_matrix.local_rg(target, pair):
                    self.assertNotIn(key, os.environ)
            with patch.object(cli_matrix, "RG_X64", cli_matrix.sha(fixture)):
                with self.assertRaises(RuntimeError):
                    with cli_matrix.local_rg("linux-x64", pair):
                        self.assertEqual(Path(os.environ[key]).read_bytes(), b"local-test")
                        self.assertEqual(os.environ[key], os.environ["GROK_SHELL_BUNDLE_RG_PATH"])
                        raise RuntimeError("build failed")
            self.assertNotIn(key, os.environ)
            self.assertNotIn("GROK_SHELL_BUNDLE_RG_PATH", os.environ)

    def test_bad_rg_is_rejected_before_build(self):
        import os
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/"fixture"
            path.write_bytes(b"bad")
            with patch.dict(os.environ, {"ASTER_K_RG_LINUX_X64":str(path)}, clear=True):
                with self.assertRaisesRegex(ValueError, "digest mismatch"):
                    with cli_matrix.local_rg("linux-x64-musl", Path(tmp)):
                        self.fail("unexpected build")
