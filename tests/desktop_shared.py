"""Exercise the shared source checks without writing to either checkout."""

import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from scripts import desktop_shared as shared


class SharedSources(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name).resolve()
        paths = patch.multiple(shared, DESKTOP=root / "desktop", WORK=root / "work",
                               MANIFEST=root / "files.txt")
        paths.start()
        self.addCleanup(paths.stop)
        shared.MANIFEST.write_text("crates/source.rs\n", encoding="utf-8")
        self.source = shared.DESKTOP / "crates/source.rs"
        self.target = shared.WORK / "crates/source.rs"
        self.source.parent.mkdir(parents=True)
        self.target.parent.mkdir(parents=True)
        self.source.write_bytes(b"fn example() {}\n")
        self.target.write_bytes(b"// local\n")

    @patch.object(shared.subprocess, "check_output", return_value=b"")
    def test_check_is_read_only_and_sync_converges(self, status):
        with self.assertRaisesRegex(SystemExit, "differ"):
            shared.sync_sources(False)
        self.assertEqual(self.target.read_bytes(), b"// local\n")
        self.assertEqual(shared.sync_sources(True), (1, 1))
        self.assertEqual(self.target.read_bytes(), self.source.read_bytes())
        self.assertEqual(shared.sync_sources(True), (1, 0))
        status.assert_called_once()

    @patch.object(shared.subprocess, "check_output", return_value=b" M source.rs")
    def test_dirty_destination(self, status):
        with self.assertRaisesRegex(SystemExit, "Preserve"):
            shared.sync_sources(True)
        self.assertEqual(self.target.read_bytes(), b"// local\n")

    def test_rejects_product_specific_code_before_copy(self):
        self.source.write_bytes(b'const TITLE: &str = "Aster";')
        with self.assertRaisesRegex(SystemExit, "Product-specific"):
            shared.sync_sources(True)
        self.assertEqual(self.target.read_bytes(), b"// local\n")

    def test_rejects_non_shared_paths(self):
        for path in ("crates/../../source.rs", "apps/web/src/i18n/en.ts",
                     "apps/web/src/api/bindings/ThreadSummary.ts"):
            with self.subTest(path=path):
                shared.MANIFEST.write_text(path + "\n", encoding="utf-8")
                with self.assertRaisesRegex(SystemExit, "Invalid"):
                    shared.sync_sources(True)


if __name__ == "__main__":
    unittest.main()
