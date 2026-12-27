"""Negative controls for the bounded production-state comparison."""
from pathlib import Path
import tempfile
import unittest

import tui_state as state


class StateTests(unittest.TestCase):
    def test_exact_language_and_multibyte_offsets(self):
        traces = list(state.traces(state.KEYS))
        self.assertEqual(len(set(traces)), 271453)
        self.assertEqual(len(traces), 271453)
        self.assertIn("AILPS", traces)
        self.assertEqual(len(set(state.traces(state.EDITOR))), 19608)
        self.assertEqual(len(set(state.traces(state.ROUTE_KEYS))), 19608)
        self.assertIn("GAIEU", traces)
        self.assertIn("AEUXE", traces)
        self.assertNotIn("GAIEUL", traces)

    def test_cross_delivery_is_reported_with_the_exact_trace(self):
        empty = (0, 0, 0, 0, 0)
        table = dict.fromkeys(state.traces(state.ROUTE_KEYS), empty)
        table["HNCQR"] = (2, 2, 0, 1, 0)
        rows = "".join("@" + trace + "\t" + "\t".join(map(str, values)) + "\n"
                       for trace, values in table.items()).encode()
        wrong = rows.replace(b"@HNCQR\t2\t2\t0\t1\t0", b"@HNCQR\t2\t2\t0\t1\t2")
        result = state.compare(table, state.ROUTE_KEYS, wrong)
        self.assertEqual(result["mismatch_count"], 1)
        self.assertEqual(result["shortest_counterexample"]["trace"], "HNCQR")
        for changed in (rows[1:], rows.replace(b"@HNCH", b"@HNCC"), rows.replace(b"\t1", b"\t-1")):
            with self.assertRaises(ValueError):
                state.compare(table, state.ROUTE_KEYS, changed)

    def test_missing_duplicate_or_reordered_prefixes_are_rejected(self):
        table = {trace: (0, "", "", "composer") for trace in state.traces("L")}
        rows = [f".{trace}\t0\t\t\tcomposer\n".encode() for trace in table]
        self.assertEqual(state.compare(table, "L", b"".join(rows))["matched"], 6)
        for malformed in (rows[:-1], rows + [rows[-1]], rows[::-1], [rows[0], *rows[:-1]]):
            with self.subTest(records=malformed), self.assertRaises(ValueError):
                state.compare(table, "L", b"".join(malformed))

    def test_projection_mutations_retain_shortest_counterexample(self):
        table = {"": (0, "", ""), "I": (3, "界", ""), "II": (6, "界界", ""),
                 "III": (9, "界界界", ""), "IIII": (12, "界界界界", ""), "IIIII": (15, "界界界界界", "")}
        rows = [f".{trace}\t{cur}\t{text}\t{queued}\tcomposer\n" for trace, (cur, text, queued) in table.items()]
        table = {trace: (*value, "composer") for trace, value in table.items()}
        for changed in ("1\t界\t\tcomposer", "3\tx\t\tcomposer", "3\t界\t界\tcomposer", "3\t界\t\tselected"):
            with self.subTest(changed=changed):
                bad = rows.copy()
                bad[1] = ".I\t" + changed + "\n"
                bad[-1] = ".IIIII\t0\t\t\tcomposer\n"
                result = state.compare(table, "I", "".join(bad).encode())
                self.assertEqual(result["mismatch_count"], 2)
                self.assertEqual(result["shortest_counterexample"]["trace"], "I")

    def test_incomplete_or_ambiguous_tlc_graph_is_rejected(self):
        initial = "State 1:\n/\\ trace = <<>>\n/\\ left = <<>>\n/\\ right = <<>>\n/\\ queued = <<>>\n"
        initial += '/\\ mode = "composer"\n'
        duplicate = initial + "\n" + initial.replace("1:", "2:")
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "states.txt.dump"
            for graph in ("", initial, duplicate, initial.replace("queued", "left")):
                with self.subTest(graph=graph), self.assertRaises(ValueError):
                    path.write_text(graph, encoding="utf-8")
                    state.parse_graph(path)


if __name__ == "__main__":
    unittest.main()
