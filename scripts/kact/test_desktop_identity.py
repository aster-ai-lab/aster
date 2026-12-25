from pathlib import Path
import subprocess
import tempfile
from unittest import TestCase

from stage_desktop import desktop_digest


class DesktopIdentity(TestCase):
    def test_uncommitted_version_and_new_source_affect_build(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            subprocess.run(["git", "init", "-q"], cwd=root, check=True)
            version = root / "Cargo.toml"
            version.write_text('version = "0.7.7"')
            subprocess.run(["git", "add", "Cargo.toml"], cwd=root, check=True)
            first = desktop_digest(root)
            version.write_text('version = "0.8.0"')
            second = desktop_digest(root)
            self.assertNotEqual(first, second)
            (root/"new.rs").write_text("fn main() {}")
            self.assertNotEqual(second, desktop_digest(root))

    def test_pinned_build_ignores_working_edits_and_detects_snapshot_changes(self):
        from unittest.mock import patch
        import stage_desktop as stage

        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            (base/"target").mkdir()
            repo = base/"client"
            modules = repo/"apps/web/node_modules"
            modules.mkdir(parents=True)
            (modules/"fixture").write_text("local")
            subprocess.run(["git", "init", "-q"], cwd=repo, check=True)
            version = repo/"apps/web/package.json"
            version.write_text("{}")
            (modules.parent/"pnpm-lock.yaml").write_text("pinned")
            (modules/".pnpm").mkdir()
            lock = modules/".pnpm/lock.yaml"
            lock.write_text("old")
            subprocess.run(["git", "add", "apps/web/package.json", "apps/web/pnpm-lock.yaml"], cwd=repo, check=True)
            tree = subprocess.check_output(["git", "write-tree"], cwd=repo, text=True).strip()
            version.write_text("edited")
            with patch.object(stage, "ROOT", base), patch.object(stage, "DESKTOP", repo), \
                    patch.object(stage, "output", return_value=tree):
                with self.assertRaisesRegex(ValueError, "dependency lock"):
                    with stage.pinned_desktop():
                        self.fail("Mismatched dependencies reached the build")
                lock.write_text("pinned")
                with self.assertRaisesRegex(ValueError, "source changed"):
                    with stage.pinned_desktop() as (root, head, digest):
                        self.assertEqual(tree, head)
                        self.assertEqual((root/"apps/web/package.json").read_text(), "{}")
                        (root/"apps/web/node_modules/fixture").write_text("build")
                        (root/"apps/web/package.json").write_text("changed")
                self.assertFalse(root.exists())
                self.assertEqual(version.read_text(), "edited")
                self.assertEqual((modules/"fixture").read_text(), "local")
