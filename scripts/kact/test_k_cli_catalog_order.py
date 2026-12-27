"""Order session logs by actual write time, including writes in the same second."""
import os
from pathlib import Path
import tempfile
import unittest

from session_contracts import CATALOG, Peer, corpus
from toolchain import EXE


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires the K pair")
class CatalogOrder(unittest.TestCase):
    def test_same_second_writes_and_exact_ties(self):
        agent = Path(os.environ["ASTER_K_PAIR"]).resolve() / ("aster-acp" + EXE)
        with tempfile.TemporaryDirectory(prefix="目录 order ") as tmp, Peer(agent, Path(tmp).resolve()) as peer:
            corpus(peer.workspace, 5)
            directory = peer.workspace / ".aster/sessions/2026-01-01"
            first, second = "item-001", "item-004"
            for fraction, expected in [(900_000_000, second), (100_000_000, first), (500_000_000, first)]:
                with self.subTest(fraction=fraction):
                    for key, nanos in [(first, 500_000_000), (second, fraction)]:
                        stamp = 1_767_225_700_000_000_000 + nanos
                        log = directory / key / (key + ".jsonl")
                        os.utime(log, ns=(stamp, stamp))
                        self.assertEqual(log.stat().st_mtime_ns, stamp)
                    page = peer.rpc(CATALOG, dict(headless="exclude", limit=1))
                    self.assertEqual(page["result"]["sessions"][0]["id"], expected)
