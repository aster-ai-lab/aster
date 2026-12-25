"""Independent qualification gates and input-selection regressions."""
from pathlib import Path
import unittest
from unittest.mock import patch

import endurance
import replay_matrix
import stage_desktop as desktop


class ReplayGroups(unittest.TestCase):
    def test_independent_suites_and_arms(self):
        names = [name for group in replay_matrix.GROUPS.values() for name in group]
        self.assertEqual(len(names), len(set(names)))
        arms = {"A":"reference", "B":"replacement"}
        fixtures = {"fixture":"fixture", "publisher":"publisher"}
        for name in names:
            params = replay_matrix.parameters(name, arms, fixtures, "directory")
            self.assertNotIn("--live", params)
            self.assertNotIn("--smoke", params)
            self.assertIn(arms["B"], params)
            if name != "plugin_contracts":
                self.assertIn(arms["A"], params)
                self.assertEqual("directory", params[params.index("--out")+1])

    def test_real_endurance_boundaries(self):
        events = list(endurance.timing(endurance.DURATION))
        self.assertEqual(len(events), 4321)
        live = [offset for tick,offset,prompt in events if prompt]
        self.assertEqual(live, list(range(0, 72*3600 + 1, 2*3600)))
        self.assertEqual(list(endurance.timing(155)),
                         [(0, 0, True), (1, 60, False), (2, 120, False), (3, 155, True)])


class Desktop(unittest.TestCase):
    def test_matching_bundled_companion_only(self):
        for target in desktop.TARGETS:
            name = desktop.binaries(target)[1]
            other = next(t for t in desktop.TARGETS if t != target)
            record = dict(target=target, build_id="paired", runtime={"probes": {name:{"build-id":"paired"}}})
            with patch.object(desktop, "validate_pair", return_value=(record, "digest", {name:"pinned"})):
                binary, evidence = desktop.companion(Path("licensed"), target)
                self.assertEqual(binary, Path("licensed/bin") / name)
                self.assertEqual(evidence["sha256"], "pinned")
                self.assertEqual(evidence["k_digest"], "digest")
                with self.assertRaisesRegex(ValueError, "target"):
                    desktop.companion(Path("licensed"), other)
                record["build_id"] = "changed"
                with self.assertRaisesRegex(ValueError, "probe"):
                    desktop.companion(Path("licensed"), target)


if __name__ == "__main__":
    unittest.main()
