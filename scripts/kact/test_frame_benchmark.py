import json
from unittest import TestCase
from frame_benchmark import encode, validate


class Framing(TestCase):
    def test_length_and_order_independent_correlation(self):
        for n in (128, 16383, 16384, 16385, 1048576):
            packet = encode(7, n)
            self.assertEqual(len(packet), n)
            self.assertEqual(json.loads(packet)["id"], 7)
            self.assertTrue(packet.endswith(b"\n"))
        rows = [dict(id=i, result={"ok":True}, jsonrpc="2.0") for i in range(4)]
        validate(rows[::-1], range(4))
        for changed in (rows[:-1], rows+[rows[0]], [dict(rows[0],id=False),*rows[1:]],
                        [dict(rows[0],result={"ok":False}),*rows[1:]]):
            with self.assertRaises(ValueError):
                validate(changed, range(4))

    def test_eof_is_separate_from_latency(self):
        from frame_benchmark import eof_result
        from queue import Queue
        q = Queue()
        q.put(None)
        self.assertEqual(eof_result(q), "dropped")
        row = dict(id=999, result={"ok":True}, jsonrpc="2.0")
        q.put(row)
        q.put(None)
        self.assertEqual(eof_result(q), "answered")
        q.put(row)
        q.put(row)
        with self.assertRaises(ValueError):
            eof_result(q)
