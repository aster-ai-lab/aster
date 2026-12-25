"""Offline regression checks for Agent protocol evidence."""
import unittest
from unittest.mock import patch

from agent_protocol_contracts import cases
from agent_protocol_live import cursor_evidence
import kimi
from protocol_audit import validate


class ProtocolEvidence(unittest.TestCase):
    def setUp(self):
        digest = kimi.digest(b"fixture")
        self.call = dict(status=200, model=kimi.MODEL, returned_model=kimi.MODEL, finish="stop",
                         stream=True, has_prompt=True, sent_finish=True, sent_usage=True,
                         response_sha256=digest, request_sha256=digest,
                         input_tokens=40, cached_tokens=10, output_tokens=2)
        self.row = dict(case="start", ok=True, exit=0, events=3, prompt_sha256=digest,
                        requests=[self.call], usage=True, provider=True, wire_valid=True,
                        replay=True, complete=True, answer=True)

    def test_protocol_corpus(self):
        entries = list(cases())
        self.assertEqual(len(entries), len({name for name, _, _ in entries}))
        self.assertGreaterEqual(len(entries), 500)
        for action in ("start", "cancel", "recover"):
            self.assertEqual({valid for _, row, valid in entries if row["command"]["action"] == action},
                             {False, True})

    def test_unverified_or_duplicate_turn_cannot_pass(self):
        validate(self.row)
        for field in ("wire_valid", "replay", "complete", "answer", "provider", "usage"):
            with self.subTest(field=field), patch.dict(self.row, {field: False}), self.assertRaises(ValueError):
                validate(self.row)
        with patch.dict(self.row, requests=[self.call, self.call]), self.assertRaises(ValueError):
            validate(self.row)
        for changes in (dict(returned_model="other"), dict(cached_tokens=None), dict(sent_usage=False),
                        dict(response_sha256=None), dict(prompt="unredacted"), dict(status=500)):
            with patch.dict(self.call, changes), self.assertRaises(ValueError):
                validate(self.row)

    def test_render_requires_javascript_and_read_receipts(self):
        tool = dict(self.call, finish="tool_calls")
        self.row.update(case="render", requests=[tool, self.call], render_verified=True, read_once=True)
        validate(self.row)
        for fields in (dict(render_verified=False), dict(read_once=False), dict(cache_verified=True),
                       dict(case="moli"), dict(requests=[self.call]), dict(requests=[tool, tool, self.call])):
            with self.subTest(fields=fields), patch.dict(self.row, fields), self.assertRaises(ValueError):
                validate(self.row)
        del self.row["render_verified"]
        with self.assertRaises(ValueError):
            validate(self.row)

    def test_moli_requires_verified_cache_and_one_read(self):
        tool = dict(self.call, finish="tool_calls")
        self.row.update(case="moli", requests=[tool, self.call], cache_verified=True, read_once=True)
        validate(self.row)
        for fields in (dict(cache_verified=False), dict(read_once=False), dict(read_once=1),
                       dict(case="start"), dict(requests=[self.call]), dict(requests=[tool, tool, self.call])):
            with self.subTest(fields=fields), patch.dict(self.row, fields), self.assertRaises(ValueError):
                validate(self.row)
        del self.row["cache_verified"]
        with self.assertRaises(ValueError):
            validate(self.row)

    def test_mutation_requires_patch_and_two_tool_calls(self):
        tool = dict(self.call, finish="tool_calls")
        self.row.update(case="write", requests=[tool, tool, self.call], patch=True)
        validate(self.row)
        with patch.dict(self.row, patch=False), self.assertRaises(ValueError):
            validate(self.row)
        with patch.dict(self.row, requests=[tool, self.call]), self.assertRaises(ValueError):
            validate(self.row)

    def test_cancellation_requires_active_tool_and_elapsed_time(self):
        self.row.update(case="cancel", cancel_ms=100, executing=True,
                        requests=[dict(self.call, finish="tool_calls")])
        del self.row["answer"]
        validate(self.row)
        for fields in (dict(executing=False), dict(cancel_ms=-1), dict(cancel_ms=None),
                       dict(requests=[self.call])):
            with patch.dict(self.row, fields), self.assertRaises(ValueError):
                validate(self.row)

    def test_reject_raw_fields_and_impossible_timings(self):
        for fields in (dict(prompt="private"), dict(ms=-1), dict(ms=float("inf")), dict(timeout=True)):
            with patch.dict(self.row, fields), self.assertRaises(ValueError):
                validate(self.row)
        with self.assertRaises(ValueError):
            validate(dict(case="cancel", ok=False, requests=[], exit=1, stderr="private", prompt_sha256="a"*64))
        self.row.update(case="cancel", cancel_ms=101, ms=100, executing=True,
                        requests=[dict(self.call, finish="tool_calls")])
        del self.row["answer"]
        with self.assertRaises(ValueError):
            validate(self.row)

    def test_reopened_identity_requires_conflict_rejection(self):
        self.row.update(case="collision", conflict_rejected=True)
        validate(self.row)
        for fields in (dict(conflict_rejected=False), dict(conflict_rejected=1), dict(replay=False),
                       dict(case="start"), dict(requests=[self.call, self.call])):
            with patch.dict(self.row, fields), self.assertRaises(ValueError):
                validate(self.row)
        del self.row["conflict_rejected"]
        with self.assertRaises(ValueError):
            validate(self.row)

    def test_saved_cursor_detects_reordered_or_missing_events(self):
        events = [{"sequence": i, "value": str(i)} for i in range(6)]
        common = dict(identity="id", schema="page", state="completed", first_available_sequence=0,
                      latest_sequence_exclusive=len(events), retention_gap=False)
        ref = dict(common, events=events)
        pages = [dict(common, events=events[i:j], after_event_sequence=i-1 if i else None,
                      next_after_event_sequence=j-1, has_more=j < len(events))
                 for i, j in [(0, 1), (1, 4), (4, 6), (6, 6)]]
        evidence = cursor_evidence(ref, pages)
        self.assertTrue(evidence["cursor_valid"])
        self.row.update(case="collision", conflict_rejected=True, events=6, **evidence)
        validate(self.row, paged=True)
        for fields in (dict(page_sizes=[1, 2, 3, 0]), dict(resumed_sha256="a"*64), dict(cursor_valid=False)):
            with patch.dict(self.row, fields), self.assertRaises(ValueError):
                validate(self.row, paged=True)
        for fields in (dict(after_event_sequence=2), dict(events=events[3:0:-1]), dict(retention_gap=True),
                       dict(has_more=False), dict(identity="wrong"), dict(next_after_event_sequence=2)):
            with patch.dict(pages[1], fields):
                self.assertFalse(cursor_evidence(ref, pages)["cursor_valid"])
        self.assertFalse(cursor_evidence(ref, pages[:-1])["cursor_valid"])
        del self.row["page_sizes"]
        with self.assertRaises(ValueError):
            validate(self.row, paged=True)

    def test_keep_failed_trials(self):
        validate(dict(case="write", ok=False, requests=[], timeout=True, prompt_sha256="a"*64))
