import unittest
from pathlib import Path

import acp_readback
from acp_runtime_audit import SPEC, SUFFIX, VERSION, inventory, sha


class Inventory(unittest.TestCase):
    def setUp(self):
        spec = SPEC["products"]["aster-acp"]
        tag = spec["tag"] + VERSION
        r = dict(schema="aster.k.acp-readback.v1", product="aster-acp", tag=tag,
                 original_receipt="1"*64, source="2"*64, source_head="3"*40,
                 runner=sha(Path(acp_readback.__file__)), remote_readback=False,
                 readback_checked=True, release_eligible=False, targets={}, files={"SHA256SUMS":"4"*64})
        for target in spec["targets"]:
            win = target.startswith("win32")
            name = tag + "-" + SUFFIX[target] + (".zip" if win else ".tar.gz")
            r["files"][name] = "5"*64
            r["targets"][target] = dict(binary="6"*64, build="7"*64, archive=name,
                                         member="aster-acp.exe" if win else "aster-acp")
        self.r = r

    def test_local_only(self):
        inventory(self.r)
        for change in [dict(remote_readback=True), dict(release_eligible=True),
                       dict(readback_checked=False), dict(source="bad"), dict(runner="0"*64),
                       dict(targets={}), dict(files={})]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                inventory({**self.r, **change})

    def test_swapped_archives(self):
        self.r["targets"]["linux-x64"]["archive"] = self.r["targets"]["linux-x64-musl"]["archive"]
        with self.assertRaises(ValueError):
            inventory(self.r)
