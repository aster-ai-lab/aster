import shutil
import subprocess
import unittest

from memory_top_proof import obligation


class MemoryTopProof(unittest.TestCase):
    def test_reject_unsupported_limit_or_length(self):
        for k, n in ((0, 0), (13, 0), (4, 5), (5, -1)):
            with self.assertRaises(ValueError):
                obligation(k, n)

    @unittest.skipUnless(shutil.which("z3"), "requires z3")
    def test_solver_rejects_mutated_search_and_shift(self):
        original = obligation(12, 12)
        for pattern, replacement in (("(> p mid0)", "(>= p mid0)"),
                                      ("(ite (> 11 lo4) 10 11)", "11"),
                                      ("(= p 12)", "(>= p 11)")):
            changed = original.replace(pattern, replacement)
            self.assertNotEqual(original, changed)
            answer = subprocess.check_output(["z3", "-in"], input=changed, text=True, timeout=10)
            self.assertEqual(answer.splitlines(), ["sat", "sat"])
