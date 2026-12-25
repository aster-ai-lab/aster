import json
from pathlib import Path
import subprocess
import tempfile
from unittest import TestCase
from unittest.mock import patch

from formal import check_json


class FormalFailure(TestCase):
    @patch("formal.subprocess.run")
    def test_preserves_failure_even_if_last_obligation_passes(self, run):
        result = dict(ok=False, summary=dict(unknown=1), functions=[dict(name="sample", obligations=[
            dict(tier="Unknown", clause="first", line=2), dict(tier="SMT-Verified", detail="x"*3000)])])
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/"failed.json"
            for status, ok in [(1, False), (0, False), (1, True)]:
                result["ok"] = ok
                run.return_value = subprocess.CompletedProcess([], status, json.dumps(result), "")
                with self.assertRaisesRegex(ValueError, "first"):
                    check_json(["k", "verify"], failure=path)
                self.assertEqual(json.loads(path.read_bytes()), result)

    @patch("formal.subprocess.run")
    def test_invalid_report_keeps_compiler_error(self, run):
        run.return_value = subprocess.CompletedProcess([], 1, "", "compiler error")
        with self.assertRaisesRegex(ValueError, "compiler error"):
            check_json(["k", "verify"])
