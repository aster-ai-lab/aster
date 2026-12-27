import json
import os
from pathlib import Path
import tempfile
import unittest

from candidate import dump
from toolchain import sha
from tui_diff import summarize
from tui_formal import check_client
from tui_qualify import check_native, evaluate


class QualificationTests(unittest.TestCase):
    def test_missing_and_malformed_receipts_fail_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "invalid").mkdir()
            (root / "invalid/report.json").write_text("{", encoding="utf-8")
            gates = evaluate(root, {"missing": lambda _: True,
                                    "invalid": lambda p: json.loads((p / "report.json").read_bytes())})
        self.assertFalse(gates["missing"]["ok"])
        self.assertFalse(gates["invalid"]["ok"])

    def test_unsupported_alias_is_a_gap_even_when_it_was_safely_rejected(self):
        registry = {"slash": [{"name": "fullscreen", "aliases": ["full"]}]}
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            report = dict(build_id="test", k_digest="k", probes_passed=True,
                          suites=dict(editor=1, input=1, queue=1, headless=1, usage=1, prompt=1, dispatch=1),
                          slash=dict(names=["full", "fullscreen"], unsupported=["full"],
                                     observed={"full": "unsupported", "fullscreen": "fullscreen"}))
            dump(root / "report.json", report)
            self.assertFalse(check_native(root, "test", "k", registry))
            report["slash"]["unsupported"] = []
            for observed in ({"fullscreen": "fullscreen"}, {"full": "minimal", "fullscreen": "fullscreen"},
                             report["slash"]["observed"]):
                report["slash"]["observed"] = observed
                dump(root / "report.json", report)
                with self.assertRaises(ValueError):
                    check_native(root, "test", "k", registry)
            report["slash"]["observed"] = dict(full="fullscreen", fullscreen="fullscreen")
            dump(root / "report.json", report)
            self.assertTrue(check_native(root, "test", "k", registry))
            with self.assertRaises(ValueError):
                check_native(root, "wrong", "k", registry)

    def test_empty_crossover_is_not_evidence(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dump(root / "report.json", dict(inputs={}, release_eligible=False, trials=[]))
            with self.assertRaises(ValueError):
                summarize(root, "switch", {}, 0)

    def test_changed_summary_cannot_remove_a_difference(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            manifest, trials = root / "manifest.json", root / "trials.jsonl"
            dump(manifest, dict(arms={}, cases={"sample": []}, script=sha(Path(__file__).with_name("tui_usage.py"))))
            trials.write_text(json.dumps(dict(case="sample", differences=["stdout"], equal=False)) + "\n",
                              encoding="utf-8")
            report = dict(manifest=sha(manifest), trials=sha(trials), total=1, passed=0, release_eligible=False)
            dump(root / "report.json", report)
            self.assertEqual(summarize(root, "usage", {}, None), (0, 1))
            report["passed"] = 1
            dump(root / "report.json", report)
            with self.assertRaises(ValueError):
                summarize(root, "usage", {}, None)

    def test_welcome_observations_cannot_stand_in_for_streaming(self):
        if not hasattr(os, "openpty"):
            self.skipTest("The terminal observer requires POSIX PTYs")
        import tui_frames
        from tui_visual import CHECKPOINTS, SIZES
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            anchor = Path(__file__)
            # Model the old checkpoint-only format without depending on an archived run.
            manifest = dict(arms={"A": "left", "B": "right"}, checkpoints=CHECKPOINTS, rows_columns=SIZES,
                            anchor=sha(anchor), script=sha(anchor.with_name("tui_visual.py")),
                            source=sha(tui_frames.SOURCE), comparison=sha(Path(tui_frames.__file__)))
            dump(root / "manifest.json", manifest)
            rows = []
            for height, width in SIZES:
                frames = []
                for event, *_ in CHECKPOINTS:
                    digest = f"{height:032x}{len(frames):032x}"
                    frames.append(dict(event=event, baseline_sha256=digest, candidate_sha256=digest, equal=True))
                rows.append(dict(rows=height, columns=width, frames=frames))
            report = dict(manifest=sha(root / "manifest.json"), total=6, passed=6, unmeasured=0,
                          release_eligible=False)

            def save_trials():
                (root / "trials.jsonl").write_text("".join(json.dumps(r) + "\n" for r in rows), encoding="utf-8")
                report.update(trials=sha(root / "trials.jsonl"), checkpoint_passed=6)
                dump(root / "report.json", report)

            save_trials()
            with self.assertRaisesRegex(ValueError, "Missing or inconsistent synchronized updates"):
                summarize(root, "visual", manifest["arms"], None, anchor)
            for row in rows:
                for frame in row["frames"]:
                    frame.update(baseline_updates=[frame["baseline_sha256"]],
                                 candidate_updates=[frame["candidate_sha256"]], sequence_equal=True)
            save_trials()
            self.assertEqual(summarize(root, "visual", manifest["arms"], None, anchor), (6, 6))
            with self.assertRaises(ValueError):
                summarize(root, "turn", manifest["arms"], None, anchor)
            rows[0]["frames"][0]["candidate_updates"].insert(0, "f" * 64)
            save_trials()
            with self.assertRaises(ValueError):
                summarize(root, "visual", manifest["arms"], None, anchor)

    def test_both_compilers_and_state_probe_must_use_the_candidate_lock(self):
        proofs = {name: dict(lane=name, k_digest="k", client_lock_sha256="p", independent_z3=2,
                             contracts_sha256="c", source_sha256="s", lock_sha256="f", ktui_sha256="t",
                             application_ffi_assumptions=1, summary=dict(smt_verified=2, assumed_ffi=0),
                             negative_controls={
                                 key: dict(counterexamples=1, function="tuipolicy::" + key, clause=clause)
                                 for key, clause in (("can_select", "current"), ("input_wait", "yield_batch"),
                                                     ("multiline_input", "literal_lines"),
                                                     ("mode_allowed", "bypass_pin"),
                                                     ("setting_reply", "exact_control"),
                                                     ("form_reply", "same_request"), ("form_step", "at_end"),
                                                     ("confirmation_remaining", "running"),
                                                     ("confirmation_expiry", "correlated_tool"),
                                                     ("resume_work", "no_active_or_uncertain_work"))
                             }) for name in ("stable", "rc")}
        matched = dict(prefixes=3, matched=3, mismatch_count=0)
        state = dict(passed=True, k=dict(k_digest="k", lock_sha256="p", binary_sha256="probe", **matched),
                     routing=dict(binary_sha256="probe", **matched),
                     rust_editor=dict(anchor_sha256="r", **matched), models={"example": {}})
        self.assertEqual(check_client(proofs, state, "k", "p", "r")["k_prefixes"], 3)
        for record, key in ((state["k"], "lock_sha256"), (proofs["rc"], "client_lock_sha256"),
                            (state["routing"], "binary_sha256"), (state["routing"], "matched"),
                            (proofs["stable"], "k_digest"), (state["rust_editor"], "anchor_sha256")):
            value = record[key]
            record[key] = "stale"
            with self.assertRaises(ValueError):
                check_client(proofs, state, "k", "p", "r")
            record[key] = value
        controls = proofs["rc"]["negative_controls"]
        for name in tuple(controls):
            record = controls.pop(name)
            with self.subTest(missing=name), self.assertRaises(ValueError):
                check_client(proofs, state, "k", "p", "r")
            controls[name] = record


if __name__ == "__main__":
    unittest.main()
