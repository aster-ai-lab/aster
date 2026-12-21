"""Hermetic checks for the pinned AsterDive source and localized overlay."""

import io
import json
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import prepare_desktop_engine as engine


class DesktopEngine(unittest.TestCase):
    def test_capture_patch_requires_exactly_one_match(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "driver.rs"
            for source in (b"missing", b"capture capture"):
                path.write_bytes(source)
                with self.assertRaises(ValueError):
                    engine.replace_once(path, "capture", "primary")
                self.assertEqual(path.read_bytes(), source)
            path.write_bytes(b"before capture after\n")
            engine.replace_once(path, "capture", "primary")
            self.assertEqual(path.read_bytes(), b"before primary after\n")

    def test_bad_digest_preserves_installed_binary(self):
        for platform, name in engine.BINARIES.items():
            with self.subTest(platform=platform), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                binary = root / name
                binary.write_bytes(b"installed")
                (root / f"asterdive-{engine.VERSION}.tar.gz").write_bytes(b"invalid")
                with self.assertRaises(ValueError):
                    engine.stage(platform, root)
                self.assertEqual(binary.read_bytes(), b"installed")

    def test_expected_source_only(self):
        prefix = f"DeskDive-{engine.VERSION}"
        for name in ("unexpected", f"{prefix}/../escape", f"{prefix}/link", f"{prefix}/src/file"):
            with self.subTest(name=name), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp) / "root"
                data = io.BytesIO()
                with tarfile.open(fileobj=data, mode="w:gz") as archive:
                    member = tarfile.TarInfo(name)
                    if name.endswith("/link"):
                        member.type = tarfile.SYMTYPE
                        member.linkname = "../escape"
                    archive.addfile(member)
                if name.endswith("/file"):
                    engine.unpack(data.getvalue(), root)
                    self.assertTrue((root / "src/file").is_file())
                else:
                    with self.assertRaises(ValueError):
                        engine.unpack(data.getvalue(), root)

    def test_hud_labels_are_scoped_and_complete(self):
        labels = json.loads(Path(engine.__file__).with_name("asterdive_hud.json").read_text(encoding="utf-8"))
        self.assertEqual(labels.pop("locales"), ["en", "zh", "zh-Hant", "ja", "ko", "de", "es", "fr"])
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp)
            (src / "overlay").mkdir()
            layout = src / "overlay/layout.rs"
            render = src / "overlay/render.rs"
            layout.write_text("STATUS_READY", encoding="utf-8")
            render.write_text("user_text", encoding="utf-8")
            with self.assertRaises(ValueError):
                engine.localize(src)
            render.write_text("user_text " + " ".join(labels), encoding="utf-8")
            engine.localize(src)
            self.assertEqual(layout.read_text(encoding="utf-8"), "aster_label(STATUS_READY)")
            self.assertTrue(render.read_text(encoding="utf-8").startswith("user_text "))
            helper = (src / "ui_copy.rs").read_text(encoding="utf-8")
            self.assertIn("ASTERDIVE_LOCALE", helper)
            for key, values in labels.items():
                self.assertIn(f"{key} => {json.dumps(values, ensure_ascii=False)}[*LANG]", helper)


if __name__ == "__main__":
    unittest.main()
