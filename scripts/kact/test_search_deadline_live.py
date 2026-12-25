import io
import unittest
from types import SimpleNamespace

from search_deadline_live import Stall, observed


class Reset(io.BytesIO):
    def read(self, n):
        raise ConnectionResetError()


class Deadline(unittest.TestCase):
    def test_disconnect(self):
        connect = b"CONNECT en.wikipedia.org:443 HTTP/1.1\r\n"
        for stream, expected in ((io.BytesIO(connect+b"\r\n"), ["fin"]),
                                 (Reset(connect+b"\r\n"), ["reset"]),
                                 (io.BytesIO(connect+b"\r\nx"), []),
                                 (Reset(connect+b"Cookie: synthetic\r\n\r\n"), []),
                                 (Reset(b"CONNECT other:443 HTTP/1.1\r\n\r\n"), [])):
            handler = object.__new__(Stall)
            handler.rfile = stream
            handler.request = SimpleNamespace(settimeout=lambda ms: None)
            handler.server = SimpleNamespace(invalid=0, connections=0, closed=[], close_types=[])
            handler.handle()
            self.assertEqual(handler.server.close_types, expected)
            self.assertEqual(handler.server.invalid, int(not expected))

    def test_observation(self):
        row = dict(steps=[dict(calls=1, step=0, session=0, answer_ok=True, correct_args=True,
                               kind="timeout", connections=1, blocked=0)], connections=1,
                   closed_ms=[4900], close_types=["reset"])
        self.assertTrue(observed(row))
        for change in [dict(closed_ms=[100]), dict(closed_ms=[4999]), dict(close_types=[]),
                       dict(connections=2), dict(steps=[row["steps"][0] | {"kind":"failure"}])]:
            self.assertFalse(observed(row | change))
