"""Exercise the real ACP index above its 64 MiB text budget."""
import os
from pathlib import Path
import tempfile
import unittest

from session_contracts import Peer
from toolchain import EXE


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires K ACP")
class RetrievalCapacity(unittest.TestCase):
    def test_recent_files_preempt_old_sources(self):
        binary = Path(os.environ["ASTER_K_PAIR"]).resolve() / ("aster-acp" + EXE)
        with tempfile.TemporaryDirectory(prefix="Index 容量 ") as tmp:
            root = Path(tmp).resolve()
            work = root / "workspace"
            work.mkdir()
            filler = b"older content   " * 32768
            self.assertEqual(len(filler), 524288)
            for i in range(128):
                path = work / f"f{i:03d}.txt"
                path.write_bytes(filler)
                os.utime(path, (1600000000, 1600000000))
            (work / "z-active.k").write_text("juniperquartz\n", encoding="utf-8")
            with Peer(binary, root) as peer:
                sid = peer.rpc("session/new", dict(cwd=str(work), mcpServers=[]))["result"]["sessionId"]

                def search(query):
                    packet = peer.rpc("_aster/workspace/search/v1", dict(
                        schema="aster.acp.workspace-search.v1", cwd=str(work), query=query,
                        sessionId=sid, operationId=f"capacity-{peer.request}"))
                    self.assertNotIn("error", packet)
                    return packet["result"]

                first = search("juniperquartz")
                self.assertIn("z-active.k", first["output"])
                self.assertTrue(first["metadata"]["truncated"])
                self.assertEqual(first["metadata"]["semantic_status"]["textBudgetBytes"], 67108864)
                (work / "f001.txt").write_bytes(b"orchidwillow\n" + filler[13:])
                (work / "zz-new.k").write_text("orchidwillow\n", encoding="utf-8")
                refreshed = search("orchidwillow")
                for name in ("f001.txt", "zz-new.k"):
                    self.assertIn(name, refreshed["output"])
                status = refreshed["metadata"]["semantic_status"]
                self.assertEqual(status["scannedFiles"], 130)
                self.assertEqual(status["omittedFiles"], 1)
                self.assertEqual(status["readFiles"], 2)
                steady = search("orchidwillow")
                self.assertEqual(steady["metadata"]["semantic_status"]["readFiles"], 0)
                self.assertEqual(steady["metadata"]["returned_results"], 2)
                self.assertIn("z-active.k", search("juniperquartz")["output"])
