"""Drive K dictation over a real PTY, a synthetic PCM helper and local STT WebSocket."""
import base64
from contextlib import ExitStack
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import tempfile
import threading
import time
import unittest
from urllib.parse import parse_qs, urlsplit

if os.name == "posix":
    from k_bombadil_slash import LEAVE, Terminal
    from k_tui_screen import Screen


HELPER = r'''#!/usr/bin/env python3
import os
from pathlib import Path
import sys
import time
assert sys.argv[1:] == ["--rate", "16000"]
assert "GROK_DEPLOYMENT_KEY" not in os.environ
assert "ASTER_CONFIG" not in os.environ
Path(os.environ["HOME"], "capture-pid").write_text(str(os.getpid()))
os.write(1, b"REA")
time.sleep(.02)
os.write(1, b"DY Synthetic device\n\x01")
time.sleep(.02)
os.write(1, b"\x00\x02\x00")
while True:
    os.write(1, b"\x01\x00\x02\x00" * 128)
    time.sleep(.04)
'''


class Speech(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def frame(self, data, opcode=1, *, fin=True):
        if isinstance(data, dict):
            data = json.dumps(data, ensure_ascii=False).encode()
        if len(data) >= 126:
            raise ValueError("Test frame exceeds the short payload size")
        self.wfile.write(bytes([(0x80 if fin else 0) | opcode, len(data)]) + data)

    def read_frame(self):
        head = self.rfile.read(2)
        if len(head) != 2:
            raise EOFError
        if not head[0] & 128 or not head[1] & 128:
            raise ValueError("Expected a final, masked client frame")
        size = head[1] & 127
        if size == 127:
            raise ValueError("Unexpected client payload length")
        if size == 126:
            size = int.from_bytes(self.rfile.read(2), "big")
        mask = self.rfile.read(4)
        data = self.rfile.read(size)
        return head[0] & 15, bytes(c ^ mask[i % 4] for i, c in enumerate(data))

    def do_GET(self):
        s = self.server
        s.handshakes.append((self.path, self.headers.get("Authorization")))
        key = self.headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        accept = base64.b64encode(hashlib.sha1(key.encode()).digest())
        self.wfile.write(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n"
                         b"Connection: Upgrade\r\nSec-WebSocket-Accept: " + accept + b"\r\n\r\n")
        self.connection.settimeout(16)
        try:
            if s.behavior == "denied":
                self.frame({"type": "error", "message": "private-server-diagnostic"})
            else:
                self.frame({"type": "transcript.created"})
            sent = False
            while True:
                op, payload = self.read_frame()
                if op == 8:
                    break
                if op == 2:
                    if len(payload) % 2 or not payload:
                        raise ValueError("Misaligned sample")
                    s.audio.extend(payload)
                    if not sent and s.behavior != "silence":
                        sent = True
                        event = json.dumps(dict(type="transcript.partial", text="实时语音"), ensure_ascii=False).encode()
                        self.frame(event[:8], fin=False)
                        self.frame(b"heartbeat", 9)
                        self.frame(event[8:], 0)
                elif op == 10:
                    s.pongs.append(payload)
                elif op == 1:
                    s.control.append(json.loads(payload))
                    if s.behavior == "segments":
                        self.frame(dict(type="transcript.partial", text="confirmed ", is_final=True))
                        self.frame(dict(type="transcript.partial", text="partial"))
                        self.frame(dict(type="transcript.done"))
                    elif s.behavior == "invalid":
                        self.frame(dict(type="transcript.done", text="\x1b[31muntrusted"))
                    else:
                        self.frame(dict(type="transcript.done", text="完成转写"))
                else:
                    raise ValueError("Unexpected data")
        except (EOFError, BrokenPipeError, ConnectionResetError):
            pass
        except Exception as error:
            s.errors.append(repr(error))
        finally:
            s.closed.set()


@unittest.skipUnless(os.name == "posix" and os.environ.get("ASTER_K_PAIR"), "requires paired K terminal")
class Voice(unittest.TestCase):
    def setUp(self):
        stack = self.enterContext(ExitStack())
        self.home = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve() / "term"
        self.term = Terminal(stack, Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True), self.home)
        self.server = s = stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), Speech))
        s.audio = bytearray()
        s.control, s.errors, s.pongs, s.handshakes = [], [], [], []
        s.closed = threading.Event()
        s.behavior = "ok"
        threading.Thread(target=s.serve_forever, args=(.01,), daemon=True).start()
        stack.callback(s.shutdown)
        self.helper = self.home / "synthetic mic"
        self.helper.write_text(HELPER)
        self.helper.chmod(0o700)
        self.pid = self.home / "capture-pid"
        self.term.env.update(GROK_CLI_CHAT_PROXY_BASE_URL=f"http://127.0.0.1:{s.server_port}/v1",
                             GROK_DEPLOYMENT_KEY="synthetic-speech", GROK_VOICE_CAPTURE=str(self.helper))
        self.addCleanup(self.assertEqual, self.term.model.requests, [])
        self.addCleanup(self.assertEqual, s.errors, [])

    def start(self):
        self.view = Screen(self.term.master, 40, 135)
        self.view.pending = self.term.start()
        self.view.observe("", "mock/gpt", "Type a message")

    def stopped(self, *, captured=True):
        self.assertTrue(self.server.closed.wait(4))
        if captured:
            pid = int(self.pid.read_text())
            with self.assertRaises(ProcessLookupError):
                os.kill(pid, 0)
        else:
            self.assertFalse(self.pid.exists())

    def close(self, draft=False):
        if draft:
            self.view.observe("\x03", "Type a message")
        self.term.turn(b"/exit\r", LEAVE)
        self.assertEqual(self.term.proc.wait(timeout=10), 0)
        self.term.close()

    def test_pcm_websocket_stream_and_enter_only_edits_the_draft(self):
        self.start()
        self.view.observe("/voice\r", "Voice dictation", "Listening", "实时语音")
        self.view.observe("\r", "完成转写")
        self.stopped()
        self.close(True)
        self.assertTrue(self.server.audio.startswith(b"\x01\x00\x02\x00"))
        self.assertEqual(self.server.control, [{"type": "audio.done"}])
        self.assertEqual(self.server.pongs, [b"heartbeat"])
        (path, auth), = self.server.handshakes
        self.assertEqual(auth, "Bearer synthetic-speech")
        endpoint = urlsplit(path)
        self.assertEqual(endpoint.path, "/v1/stt")
        self.assertEqual(parse_qs(endpoint.query), dict(sample_rate=["16000"], language=["en"],
                         encoding=["pcm"], interim_results=["true"], endpointing=["400"]))

    def test_function_key_stop_preserves_editor_and_escape_finishes(self):
        self.start()
        self.view.observe("prefix ", "prefix")
        self.view.observe("\x1b[19~", "实时语音")
        self.view.observe("\x1b", "prefix 完成转写")
        self.stopped()
        self.server.closed.clear()
        self.server.behavior = "segments"
        self.view.observe("\x00", "实时语音")
        self.view.observe("\x1b[19~", "prefix 完成转写confirmed partial")
        self.stopped()
        self.close(True)
        self.assertEqual(len(self.server.handshakes), 2)

    def test_control_c_discards_partial_and_reaps_the_capture_helper(self):
        self.start()
        self.view.observe("/voice\r", "实时语音")
        self.view.observe("\x03", "Type a message")
        self.stopped()
        self.assertFalse(self.server.control)
        self.close()

    def test_provider_denial_does_not_open_input_or_show_service_details(self):
        self.server.behavior = "denied"
        self.start()
        page = self.view.observe("/voice\r", "Speech recognition unavailable", "Esc close")
        self.assertNotIn("private-server-diagnostic", page)
        self.stopped(captured=False)
        self.view.observe("\x1b", "Type a message")
        self.close()

    def test_silence_timeout_is_bounded(self):
        self.server.behavior = "silence"
        self.start()
        then = time.monotonic()
        self.view.observe("/voice\r", "Listening")
        self.view.observe("", "No speech was detected", "Voice stopped")
        self.assertGreater(time.monotonic() - then, 9)
        self.stopped()
        self.view.observe("\x1b", "Type a message")
        self.close()

    def test_disabled_feature_and_extra_arguments_are_local(self):
        self.term.env["GROK_VOICE_MODE"] = "false"
        self.start()
        self.view.observe("/voice\r", "Voice mode is disabled")
        self.view.observe("\x1b", "Type a message")
        self.view.observe("/voice extra\r", "Unsupported")
        self.assertFalse(self.server.handshakes)
        self.assertFalse(self.pid.exists())
        self.close()

    def test_text_with_terminal_controls_is_rejected(self):
        self.server.behavior = "invalid"
        self.start()
        self.view.observe("\x00", "实时语音")
        self.view.observe("\r", "Speech recognition unavailable")
        self.stopped()
        self.view.observe("\x1b", "Type a message")
        self.close()
