import unittest
from pathlib import Path

import tui_proof as proof


def receipt(native=False, ffi=False):
    solver = "builtin" if native else "cross-check:builtin+z3"
    assumptions = [{"name": "write_stderr", "tier": "Assumed (FFI)"}] if ffi else []
    summary = dict(smt_verified=1, compiler_proved=0, assumed_ffi=len(assumptions), freeze_ok=True,
                   unknown=0, weak_spec=0, vacuous=0, cached_hits=0, counterexamples=0, failed=0,
                   bounded_checked=0, cross_checked=1, cross_disagreements=0, smt2_emitted=1)
    obligation = dict(kind="ensures", tier="SMT-Verified", clause="current", expr="predicate",
                      cached=False, solver=solver)
    fn = dict(name="tuipolicy::can_select", file=proof.POLICY.as_posix(), obligations=[obligation])
    return dict(ok=True, solver=solver, summary=summary, functions=[fn], assumed_ffi=assumptions,
                escape_hatches="")


class TuiProof(unittest.TestCase):
    def setUp(self):
        self.project = Path.cwd().resolve()
        self.native, self.cross, self.linked = receipt(native=True), receipt(), receipt(ffi=True)

    def check(self):
        return proof.check_proofs(self.project, self.native, self.cross, self.linked)

    def test_only_entry_allows_accounted_ffi(self):
        self.assertEqual(self.check(), 1)
        self.cross = receipt(ffi=True)
        with self.assertRaisesRegex(ValueError, "FFI"):
            self.check()

    def test_empty_and_duplicate_inventories(self):
        for n in (0, 2):
            for report in self.native, self.cross, self.linked:
                report["functions"] = receipt()["functions"] * n
                report["summary"].update(smt_verified=n, cross_checked=n, smt2_emitted=n)
            with self.assertRaises(ValueError):
                self.check()

    def test_rejects_drift_even_when_totals_match(self):
        self.linked["functions"][0]["obligations"][0]["expr"] = "different"
        with self.assertRaisesRegex(ValueError, "differ"):
            self.check()
        self.linked = receipt(ffi=True)
        self.linked["functions"][0]["file"] = "verification/shadow.k"
        with self.assertRaisesRegex(ValueError, "source"):
            self.check()

    def test_rejects_incomplete_or_unsafe_proof(self):
        for key, bad in (("freeze_ok", False), ("cached_hits", 1), ("unknown", 1), ("vacuous", 1),
                         ("weak_spec", 1), ("compiler_proved", 1), ("smt2_emitted", 0),
                         ("cross_disagreements", 1), ("counterexamples", 1), ("bounded_checked", 1)):
            with self.subTest(key=key), self.assertRaises(ValueError):
                self.cross = receipt()
                self.cross["summary"][key] = bad
                self.check()

    def test_undisclosed_assumption_or_cached_clause(self):
        self.linked["summary"]["assumed_ffi"] = 0
        with self.assertRaisesRegex(ValueError, "FFI"):
            self.check()
        self.linked = receipt(ffi=True)
        self.linked["functions"][0]["obligations"][0]["cached"] = True
        with self.assertRaisesRegex(ValueError, "cached"):
            self.check()


if __name__ == "__main__":
    unittest.main()
