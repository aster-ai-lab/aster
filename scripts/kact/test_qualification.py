"""Qualification profiles, command selection and admission checks without network access."""
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest

import qualification as q


class Profiles(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.profile = self.root / "inputs.json"
        self.spec = {}
        for name in q.BASE.union(*q.NEEDS.values()):
            path = self.root / name
            self.spec[name] = str(path)
            if name in q.DIRECTORIES:
                path.mkdir()
            elif name != "out":
                path.touch()

    def inputs(self, phase, spec=...):
        self.profile.write_text(json.dumps(self.spec if spec is ... else spec), encoding="utf-8")
        return q.inputs(self.profile, phase)

    def test_duplicate_unknown_missing_and_invalid_inputs(self):
        self.profile.write_text('{"out": "one", "out":"two"}', encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "duplicate_profile_key"):
            q.inputs(self.profile, "smoke")
        bad = [None, [], {}, {"baseline": "A"}, {k: v for k, v in self.spec.items() if k != "fixture"}]
        bad.extend(self.spec | {k: "override"} for k in
                   ["model", "url", "key", "command", "seed", "tasks", "price", "environment", "limit", "repeat"])
        bad.extend(self.spec | {"baseline": value} for value in
                   ["", " \n", "\0", True, [str(self.root)], self.spec["helper"], self.spec["candidate"]])
        for data in bad:
            with self.subTest(data=data), self.assertRaises(ValueError):
                self.inputs("features", data)

    def test_paths_and_required_components(self):
        for phase, needed in q.NEEDS.items():
            keys = q.BASE | set(needed)
            data = {key: self.spec[key] for key in keys}
            paths = self.inputs(phase, data)
            self.assertEqual(set(paths), keys)
            self.assertEqual(paths["out"], self.root / "out" / phase)
            for drop in keys:
                with self.assertRaisesRegex(ValueError, "missing_profile_field"):
                    self.inputs(phase, {k:v for k, v in data.items() if k != drop})
        self.assertFalse((self.root / "out").exists())

    def test_no_model_call_without_explicit_flag(self):
        self.inputs("primary")
        result = subprocess.run([sys.executable, q.__file__, "--phase", "primary", "--profile", self.profile],
                                capture_output=True, timeout=15)
        self.assertEqual(result.returncode, 2)
        self.assertIn(b"--live", result.stderr)
        self.assertFalse((self.root / "out").exists())

    def test_primary_cannot_be_reduced_by_smoke_or_resume(self):
        for phase in ("smoke", "primary"):
            for resume in (True, False):
                driver, report = q.plan(phase, self.inputs(phase), resume)
                name, args, out, proof = driver
                self.assertEqual((name, proof), ("paired_run", "sealed.json"))
                self.assertEqual(report[0], "paired_report")
                self.assertEqual(report[3], "report.json")
                self.assertEqual(out, report[2])
                self.assertEqual("--require-pass" in report[1], phase == "primary")
                self.assertEqual("--resume" in args, resume)
                self.assertIn("--live", args)
                self.assertEqual("--tasks" in args, phase == "smoke")
                self.assertEqual("--repeat" in args, phase == "smoke")

    def test_switch_and_client_plans(self):
        phases = {phase: list(q.plan(phase, self.inputs(phase), False)) for phase in q.NEEDS}
        self.assertEqual(len(phases["switch"]), len(q.SWAPS))
        self.assertEqual([cmd[2].name for cmd in phases["switch"]], list(q.SWAPS))
        self.assertIn("--meter", phases["features"][0][1])
        self.assertEqual(phases["features"][1][0], "feature_report")
        for client in ("tui", "desktop"):
            name, args, _, _ = phases["client-"+client][0]
            self.assertEqual(name, "client_trials")
            self.assertEqual(args[args.index("--client")+1], client)
            self.assertNotIn("--cases", args)
        for phase in ("protocols", "browser"):
            runner, args, _, _ = phases[phase][0]
            self.assertEqual(runner, "provider_kimi" if phase == "protocols" else "provider_browser")
            self.assertIn("--live", args)
            self.assertEqual(("--browser" in args), phase == "browser")
            self.assertNotIn("--protocols", args)
        for phase in ("switch", "native-tui", "protocols", "browser"):
            with self.assertRaisesRegex(ValueError, "does_not_support_resume"):
                list(q.plan(phase, self.inputs(phase), True))

    @unittest.skipUnless(os.name == "posix", "uses local POSIX test executables")
    def test_pair_identity_and_same_bytes(self):
        paths = self.inputs("smoke")

        def executable(side, binary, identity, suffix=""):
            item = paths[side] / binary
            item.write_text("#!/bin/sh\ntest \"$1\" = --build-id || exit 3\necho aster-cli-pair-v1:" +
                            identity + ":test\n#" + suffix + "\n", encoding="utf-8")
            item.chmod(0o700)

        for side in ("baseline", "candidate"):
            for binary in ("aster", "aster-acp"):
                executable(side, binary, "a")
        with self.assertRaisesRegex(ValueError, "identical_arms"):
            q.pairs(paths)
        executable("candidate", "aster-acp", "a", "different bytes")
        with self.assertRaisesRegex(ValueError, "identical_arms"):
            q.pairs(paths)
        executable("candidate", "aster-acp", "b")
        with self.assertRaisesRegex(ValueError, "pair_mismatch"):
            q.pairs(paths)
        executable("candidate", "aster", "b")
        valid = q.pairs(paths)
        self.assertNotEqual(valid["A"]["acp_sha256"], valid["B"]["acp_sha256"])


if __name__ == "__main__":
    unittest.main()
