from copy import deepcopy
import csv
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import contracts
from quality import HISTORICAL
from toolchain import ROOT, TARGET
import tui_e2e
import tui_e2e_inventory as inventory


WIRE = "acp_conformance_stdio"
WIRE_TABLE = ROOT / "docs/evidence/code/2026-11-20-acp-musl-static/acp-v1-conformance-x86_64.md"


class TuiE2E(unittest.TestCase):
    def setUp(self):
        # Independent mutable inputs for comparison tests, never qualification receipts.
        suites = {name: dict(ok=True, cases={}) for name in (WIRE, "startup_error")}
        with (HISTORICAL / "contracts.csv").open(encoding="utf-8", newline="") as stream:
            for row in csv.DictReader(stream):
                if row["suite"] in suites:
                    suites[row["suite"]]["cases"][row["case"]] = row["K"]
        suites[WIRE]["acp_cases"] = contracts.observation(WIRE_TABLE, 0, 0)["acp_cases"]
        self.records = {arm: deepcopy(suites) for arm in "AB"}

    def test_historical_acp_inventory(self):
        with (HISTORICAL / "contracts.csv").open(encoding="utf-8", newline="") as stream:
            rows = list(csv.DictReader(stream))
        self.assertEqual(len(rows), 244)
        self.assertEqual(len({(r["suite"], r["case"]) for r in rows}), len(rows))
        self.assertEqual(len(tui_e2e.ACP_SUITES), 27)
        self.assertCountEqual(tui_e2e.ACP_SUITES, {r["suite"] for r in rows})
        self.assertEqual(sum(r["K"] == "ignored" for r in rows), 5)
        self.assertEqual([r["K"] for r in rows if r["suite"] == "shipped_tui_e2e"
                          and r["case"] == tui_e2e.GOAL], ["ok"])

    def test_matching_contract_fixtures_pass(self):
        self.assertTrue(tui_e2e.compare(self.records, [WIRE, "startup_error"]))

    def test_requires_both_arms_and_every_requested_suite(self):
        self.assertFalse(tui_e2e.compare({"A": self.records["A"]}, [WIRE]))
        self.assertFalse(tui_e2e.compare(self.records, []))
        del self.records["B"]["startup_error"]
        self.assertFalse(tui_e2e.compare(self.records, [WIRE, "startup_error"]))

    def test_matching_missing_reports_are_incomplete(self):
        for suites in self.records.values():
            del suites[WIRE]["acp_cases"]
        self.assertFalse(tui_e2e.compare(self.records, [WIRE]))

    def test_matching_truncated_reports_are_incomplete(self):
        for suites in self.records.values():
            del suites[WIRE]["acp_cases"]["initialize-version"]
        self.assertFalse(tui_e2e.compare(self.records, [WIRE]))

    def test_matching_failed_wire_assertions_cannot_pass(self):
        for suites in self.records.values():
            suites[WIRE]["acp_cases"]["initialize-version"] = "FAIL: protocol mismatch"
        self.assertFalse(tui_e2e.compare(self.records, [WIRE]))

    def test_matching_totals_with_different_assertion_names_are_rejected(self):
        wire = self.records["B"][WIRE]["acp_cases"]
        wire["other"] = wire.pop("initialize-version")
        self.assertFalse(tui_e2e.compare(self.records, [WIRE]))

    def test_real_cargo_inventory_includes_mixed_suites(self):
        targets = inventory.inventory()
        self.assertEqual(len(targets), 57)
        self.assertEqual(sum(t["source"].startswith("apps/aster/") for t in targets.values()), 9)
        self.assertEqual(len(inventory.EXTRA) + len(inventory.SEPARATE), 21)
        self.assertEqual({k for k, v in targets.items() if v["group"] == "fixed"}, set(tui_e2e.SUITES))
        self.assertEqual(targets["cursor_native_tools_live"]["group"], "cursor-account")
        self.assertEqual(targets["long_horizon_preflight"]["group"], "fixed")
        self.assertEqual(targets[inventory.LIVE]["group"], "fixed")
        if TARGET == "darwin-arm64":
            self.assertEqual(len(tui_e2e.SUITES), 44)
            self.assertEqual(len(targets[inventory.LIVE]["ignored"]), 21)
        rows = [(k, v["source"]) for k, v in targets.items()]
        for changed in (rows[:-1], rows + [("new", "apps/aster/tests/new.rs")], rows + rows[:1]):
            with self.assertRaises(ValueError):
                inventory.classify(changed)

    def test_matching_ignored_or_missing_wire_assertions_do_not_pass(self):
        for suites in self.records.values():
            suites["startup_error"]["cases"]["unreviewed"] = "ignored"
            wire = suites[WIRE]["acp_cases"]
            wire["other"] = wire.pop("initialize-version")
        self.assertFalse(tui_e2e.compare(self.records, ["startup_error"]))
        self.assertFalse(tui_e2e.compare(self.records, [WIRE]))

    def test_goal_must_pass_as_an_independent_case_on_both_arms(self):
        name = "shipped_tui_e2e"
        for suites in self.records.values():
            suites[name] = dict(ok=True, cases={"offline": "ok", tui_e2e.GOAL: "ignored",
                                                "shipped_bound_goal_real_llm": "ignored"})
        self.assertFalse(tui_e2e.compare(self.records, [name]))
        for suites in self.records.values():
            suites[name]["goal"] = dict(ok=True, cases={tui_e2e.GOAL: "ok"})
        self.assertTrue(tui_e2e.compare(self.records, [name]))
        self.records["B"][name]["goal"]["cases"] = {"another": "ok"}
        self.assertFalse(tui_e2e.compare(self.records, [name]))

    def test_rejects_changed_ignores_and_exact_provider_or_missing_case(self):
        name = "cursor_account_tui_e2e"
        restricted = list(inventory.IGNORED[name])
        with tempfile.TemporaryDirectory(prefix="路径 with spaces ") as tmp:
            root = Path(tmp)
            ignored = "".join(case + ": test\n" for case in restricted)
            (root / (name + ".list")).write_text("offline: test\n" + ignored, encoding="utf-8")
            path = root / (name + ".ignored")
            path.write_text(ignored, encoding="utf-8")
            self.assertEqual(tui_e2e.selection(root, name, "offline"), {"offline"})
            for exact in [*restricted, "missing"]:
                with self.assertRaises(ValueError):
                    tui_e2e.selection(root, name, exact)
            for changed in (ignored + "offline: test\n", ignored + ignored, ""):
                path.write_text(changed, encoding="utf-8")
                with self.assertRaises(ValueError):
                    tui_e2e.selection(root, name)

    def test_account_replays_require_complete_two_arm_offline_evidence(self):
        report = inventory.replay_coverage(self.records)
        self.assertEqual(len(report), 4)
        verified = dict.fromkeys(report, True)
        for name in report:
            verified[name] = False
            self.assertTrue(inventory.replay_coverage(self.records, verified)[name]["missing"])
            verified[name] = True
            self.assertFalse(inventory.replay_coverage(self.records, verified)[name]["missing"])
        self.assertTrue(all(row["missing"] and not row["passed"] for row in report.values()))
        with (HISTORICAL / "contracts.csv").open(encoding="utf-8", newline="") as stream:
            historical = {(r["suite"], r["case"]) for r in csv.DictReader(stream) if r["K"] == "ok"}
        required = {(case["suite"], case["case"]) for row in report.values() for case in row["observed"].values()}
        self.assertEqual(len(required), 8)
        self.assertLessEqual(required, historical)
        name = "shipped_bound_goal_real_llm"
        template = "first_run_template_is_loaded_before_opening_a_session"
        with patch.dict(inventory.REPLAYS, {name: {"template": ("startup_error", template)}}):
            self.assertTrue(inventory.replay_coverage(self.records)[name]["passed"])
            for state in ("ignored", "FAILED"):
                self.records["B"]["startup_error"]["cases"][template] = state
                self.assertFalse(inventory.replay_coverage(self.records)[name]["passed"])
            del self.records["B"]["startup_error"]
            self.assertFalse(inventory.replay_coverage(self.records)[name]["passed"])
        with patch.dict(inventory.REPLAYS, clear=True), self.assertRaises(ValueError):
            inventory.replay_coverage(self.records)

    def test_replay_requires_complete_raw_log_and_exact_listing(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "startup_error.ignored").write_bytes(b"")
            listing = root / "startup_error.list"
            listing.write_bytes(b"offline: test\n")
            log = root / "startup_error.log"
            line = b"test offline ... ok\n"
            summary = b"test result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out;\n"
            log.write_bytes(line + summary)
            row = dict(contracts.observation(log, 0, 1), discovered=1, unobserved=[])
            tui_e2e.audit(root, "startup_error", row)
            listing.write_bytes(b"offline: test\nmissing: test\n")
            with self.assertRaises(ValueError):
                tui_e2e.audit(root, "startup_error", row)
            listing.write_bytes(b"offline: test\n")
            for raw in (line, line + line + summary, line.replace(b"ok", b"FAILED") + summary):
                log.write_bytes(raw)
                parsed = contracts.observation(log, 0, 1)
                self.assertFalse(parsed["ok"])
                row["log_sha256"] = parsed["log_sha256"]
                with self.assertRaises(ValueError):
                    tui_e2e.audit(root, "startup_error", row)


if __name__ == "__main__":
    unittest.main()
