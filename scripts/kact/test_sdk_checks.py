"""Negative controls for the offline SDK witnesses and privacy checks."""
from copy import deepcopy
import hashlib
from pathlib import Path
from types import SimpleNamespace
import tempfile
import unittest

import sdk_checks
import k_bombadil_backend
from sdk_scenarios import ASSET, prepare, challenge, check, WORKER, HARBOR, NOTE, SCENARIOS


class Checks(unittest.TestCase):
    def test_agent_release_uses_repository_fixture_in_isolation(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            work = root / "work"
            work.mkdir()
            prepare("agent_release", root, work, "Maple37", "record release")
            self.assertEqual((work.parent / "asset.acl").read_bytes(), ASSET.read_bytes())
            self.assertFalse((work / "asset.acl").exists())

    def test_backend_rejects_incomplete_source_copy_before_launch(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            copy = root / ASSET.relative_to(k_bombadil_backend.ROOT)
            copy.parent.mkdir(parents=True)
            for content in (None, b"wrong fixture"):
                if content is not None:
                    copy.write_bytes(content)
                with self.assertRaisesRegex(ValueError, "asset.acl"):
                    k_bombadil_backend.exercise(root, root, root, False)

    def test_sdk_receipt_cannot_hide_substitution_or_omission(self):
        status = {name: hashlib.sha256(("OK " + name).encode()).hexdigest()
                  for name in (*SCENARIOS, *sdk_checks.EDGES)}
        row = dict(passed=list(sdk_checks.ACTIONS), checked=status, release_eligible=False, probe="a", edges="b")
        sdk_checks.validate(row, "a", "b")
        for key, value in [("probe", "changed"), ("edges", "changed"), ("release_eligible", True),
                           ("passed", row["passed"][:-1] + row["passed"][:1])]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                sdk_checks.validate(dict(row, **{key: value}), "a", "b")
        for field in ("worker", "memory_empty", "agent_protocol.cancel"):
            altered = deepcopy(row)
            del altered["checked"][field]
            with self.subTest(field=field), self.assertRaises(ValueError):
                sdk_checks.validate(altered, "a", "b")
        status["agent_protocol.cancel"] = status["agent_protocol.start"]
        with self.assertRaisesRegex(ValueError, "wrong edge response"):
            sdk_checks.validate(row, "a", "b")

    def test_role_boundaries(self):
        prompt = WORKER + "Cedar182. No extra text."
        self.assertIsNone(challenge([dict(role="user", content=prompt)]))
        self.assertEqual(challenge([dict(role="system", content=prompt)]), "Cedar182")
        with self.assertRaisesRegex(ValueError, "sibling"):
            challenge([dict(role="system", content=prompt), dict(role="developer", content=HARBOR + "Harbor81.")])

    def test_unsupported_memory_must_not_survive(self):
        events = ["turn", "retention"] * 2
        server = SimpleNamespace(code="marker", events=events, turns=[[], []])
        row = dict(same_id=True, closed=True, duplicate_rejected=True, before=2, restored=2, after=4,
                   event_count=2, first="done", streamed="done", second="done", memory1=1, memory2=1,
                   memory_visible=True, memory_restored=True, messages_added=0)
        server.active = None
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            check("unsupported", row, server, work)
            server.turns[1].append(NOTE)
            with self.assertRaisesRegex(ValueError, "evidence admission"):
                check("unsupported", row, server, work)
            server.turns[1].clear()
            disk = work/".aster/memory/durable_memory"
            disk.mkdir(parents=True)
            (disk/"x.bin").write_bytes(NOTE.encode())
            with self.assertRaisesRegex(ValueError, "evidence admission"):
                check("unsupported", row, server, work)

    def test_partial_vectors_and_empty_event_page_are_not_success(self):
        server = SimpleNamespace(code="marker", active=None)
        row = dict(same_id=True, closed=True, duplicate_rejected=True, before=2, restored=2, after=4,
                   event_count=5, first="done", streamed="done", vector_records=2, coverage_bps=10000,
                   semantic_hit=True, hybrid_hit=True, messages_added=0)
        check("retrieval", row, server, Path("."))
        for key in ("event_count", "vector_records", "coverage_bps", "hybrid_hit", "semantic_hit"):
            with self.subTest(key=key), self.assertRaises(ValueError):
                check("retrieval", dict(row, **{key: 0}), server, Path("."))


if __name__ == "__main__":
    unittest.main()
