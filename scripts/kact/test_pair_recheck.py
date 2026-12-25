from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase

from pair_recheck import pinned_binary
from toolchain import sha


class Recheck(TestCase):
    def test_reject_mismatch_missing_and_symlink(self):
        with TemporaryDirectory() as tmp:
            f = Path(tmp)/"sample"
            f.write_bytes(b"example")
            digest = sha(f)
            self.assertEqual(pinned_binary(f, digest), digest)
            with self.assertRaises(ValueError):
                pinned_binary(f, "0"*64)
            link = f.with_suffix(".exe")
            with self.assertRaises(ValueError):
                pinned_binary(link, digest)
            link.symlink_to(f)
            with self.assertRaises(ValueError):
                pinned_binary(link, digest)
