"""Exercise the final TLC parser and fail-closed proof audit without external tools."""
import tempfile
from pathlib import Path
from unittest import TestCase
from unittest.mock import patch

import formal
import formal_audit
from toolchain import sha


TLC = """Progress(10) at test: 2,409 states generated, 884 distinct states found, 0 states left on queue.
Model checking completed. No error has been found.
2409 states generated, 884 distinct states found, 0 states left on queue.
The depth of the complete state graph search is 10.
"""


class FormalAudit(TestCase):
    def test_progress_line_cannot_replace_final_summary(self):
        self.assertEqual(formal.tlc_counts(TLC), dict(generated=2409, distinct=884, depth=10))
        for invalid in (TLC.replace("2409", "409"), TLC + TLC, TLC.replace("No error", "Error"),
                        TLC.replace("2409", "2,409"), TLC.replace("0 states left", "1 states left")):
            with self.assertRaises(ValueError):
                formal.tlc_counts(invalid)

    def test_model_sources_and_final_log_must_agree(self):
        with tempfile.TemporaryDirectory(prefix="K 证据 ") as temp:
            root = Path(temp)
            model = root / "model"
            model.mkdir()
            for name in ("TurnQueue.tla", "TurnQueue.cfg"):
                (root / name).write_bytes(b"test")
                (model / name).write_bytes(b"test")
            (root / "tlc.log").write_text(TLC, encoding="utf-8")
            data = dict(tla_sha256=formal.TLC_SHA, files={p.name: sha(p) for p in model.iterdir()},
                        **formal.tlc_counts(TLC))
            with patch.object(formal, "MODEL", root):
                self.assertEqual(formal_audit.check_model(root, "TurnQueue", data), 884)
                for key in ("depth", "generated", "distinct", "tla_sha256"):
                    with self.assertRaises(ValueError):
                        formal_audit.check_model(root, "TurnQueue", data | {key: 0})
                (model / "TurnQueue.cfg").write_bytes(b"drift")
                with self.assertRaises(ValueError):
                    formal_audit.check_model(root, "TurnQueue", data)

    def test_unproved_or_cached_result_fails(self):
        summary = dict(unknown=0, weak_spec=0, vacuous=0, cached_hits=0, counterexamples=0, failed=0,
                       bounded_checked=0, assumed_ffi=0, freeze_ok=True, smt_verified=1)
        data = dict(ok=True, summary=summary, solver="builtin", escape_hatches="", assumed_ffi=[])
        formal_audit.check_report(data, 1, native=True)
        for key in summary:
            with self.assertRaises(ValueError):
                formal_audit.check_report(data | {"summary": summary | {key: not summary[key]}}, 1, native=True)

    def test_changed_inputs_fail_before_running_tools(self):
        with tempfile.TemporaryDirectory(prefix="audit 副本 ") as temp:
            out = Path(temp)
            for folder in (out, out / "deadline"):
                (folder / "smt").mkdir(parents=True)
                for name in ("builtin.json", "k-proof.json", "proof.cert", "certificate.json", "z3.json",
                             "linked.json", "linked-sdk.json", "linked-protocol.json", "smt/clause.smt2"):
                    (folder / name).write_bytes(b"test")
            (out / "tlc.log").write_text(TLC, encoding="utf-8")
            report = dict(schema="aster.k.proofs.v1", release_eligible=False, k_sources="same", lane="stable",
                          compiler_version=formal_audit.VERSION, runner_sha256=sha(Path(formal.__file__)),
                          artifacts=formal.artifacts(out))
            formal.dump(out / "report.json", report)
            for name in ("proof.cert", "deadline/linked-sdk.json", "tlc.log", "smt/clause.smt2"):
                path = out / name
                original = path.read_bytes()
                path.write_bytes(b"changed")
                with self.assertRaisesRegex(ValueError, "Changed formal artifacts"):
                    formal_audit.check_lane(out, False, "same")
                path.write_bytes(original)
            for rc, digest in ((False, "other"), (True, "same")):
                with self.assertRaisesRegex(ValueError, "Wrong K source"):
                    formal_audit.check_lane(out, rc, digest)
