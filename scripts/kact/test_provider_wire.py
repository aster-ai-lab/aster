"""Deterministic checks of the metering adapter. No network or user files."""
import io
import json
import struct
import unittest
from types import SimpleNamespace

from kimi import MODEL
import provider_cursor as cursor
import provider_wire as wire


def sse(*events, done=True):
    frames = ["data: " + wire.encoded(e) + "\n\n" for e in events]
    return ("".join(frames) + ("data: [DONE]\n\n" if done else "")).encode()


def event(delta, finish=None, model=MODEL):
    return dict(model=model, choices=[dict(index=0, delta=delta, finish_reason=finish)])


def receipts():
    return dict(choices=[], usage=dict(prompt_tokens=23, completion_tokens=9, total_tokens=32,
                                       prompt_tokens_details=dict(cached_tokens=11)))


def fragment(index=0, key="c", name="read", args="{}"):
    return dict(index=index, id=key, type="function", function=dict(name=name, arguments=args))


def chunks(*parts):
    return b"".join(b"%x\r\n" % len(part) + part + b"\r\n" for part in parts) + b"0\r\n\r\n"


class ProtocolTests(unittest.TestCase):
    def test_missing_cache_split_is_never_an_invented_zero(self):
        end = receipts()
        del end["usage"]["prompt_tokens_details"]
        text, calls, usage = wire.aggregate(sse(event(dict(content="ok"), "stop"), end))
        self.assertIsNone(wire.cache_read(usage))
        for protocol, key in (("gemini", "cachedContentTokenCount"), ("openai-responses", "cached_tokens"),
                              ("anthropic", "cache_read_input_tokens")):
            self.assertNotIn(key, wire.encoded(list(wire.native_events(protocol, text, calls, usage))))
        counts = next(wire.native_events("anthropic", text, calls, receipts()["usage"]))["message"]["usage"]
        self.assertEqual(counts, dict(input_tokens=12, cache_read_input_tokens=11, output_tokens=0))

    def test_stream_reassembly_interleaved_calls_and_non_ascii(self):
        payload = sse(event(dict(content="路径")), event(dict(tool_calls=[
            fragment(args='{"path":'), fragment(1, "other", "ls", '{"dir":"."}')])),
            event(dict(tool_calls=[fragment(0, "", "", '"文.txt"}')]), "tool_calls"), receipts())
        text, calls, usage = wire.aggregate(payload)
        self.assertEqual(text, ["路径"])
        self.assertEqual(calls, [dict(id="c", name="read", arguments='{"path":"文.txt"}'),
                                 dict(id="other", name="ls", arguments='{"dir":"."}')])
        self.assertEqual(usage, receipts()["usage"])
        for name in ("gemini", "anthropic", "openai-responses"):
            raw, count = wire.transcode(name, payload)
            self.assertEqual(count, 2)
            data = [json.loads(line[5:]) for line in raw.splitlines() if line.startswith(b"data:")]
            self.assertTrue(data)
            self.assertIn("文.txt", wire.encoded(data))
        frames, count = cursor.Connect(None).reply(payload)
        self.assertEqual(count, 2)
        peer = cursor.Connect(SimpleNamespace(rfile=io.BytesIO(chunks(frames[:2], frames[2:7], frames[7:]))))
        self.assertEqual(peer.receive(), {"interactionUpdate": {"stepStarted": {}}})
        self.assertEqual(peer.receive()["interactionUpdate"]["textDelta"]["text"], "路径")
        self.assertEqual(peer.receive()["interactionUpdate"]["toolRequestsListed"]["callCount"], 2)
        self.assertEqual(peer.receive()["execServerMessage"]["mcpArgs"]["args"], {"path": "文.txt"})
        self.assertEqual(peer.receive()["execServerMessage"]["execId"], "other")

    def test_reject_incomplete_or_unbound_stream(self):
        text = event(dict(content="ok"), "stop")
        end = receipts()
        invalid = [
            sse(text),
            sse(text, end, done=False),
            sse(text, end) + sse(text, end),
            sse(event(dict(content="ok"), "stop", "different"), end),
            sse(event(dict(content="ok"), "length"), end),
            sse(text, text, end),
            sse(event(dict(tool_calls=[fragment(2)]), "tool_calls"), end),
            sse(event(dict(tool_calls=[fragment(0), fragment(1)]), "tool_calls"), end),
            sse(event(dict(tool_calls=[fragment(args="[]")]), "tool_calls"), end),
            sse(event(dict(content="ok"), "tool_calls"), end),
            sse(event(dict(content="ok"), "stop"), dict(usage={"prompt_tokens": 7, "completion_tokens": 1})),
        ]
        for index, raw in enumerate(invalid):
            with self.subTest(index=index), self.assertRaises(ValueError):
                wire.aggregate(raw)
        for replacement in (dict(total_tokens=100), dict(completion_tokens=-1),
                            dict(prompt_tokens_details=dict(cached_tokens=24))):
            changed = receipts()
            changed["usage"].update(replacement)
            with self.assertRaisesRegex(ValueError, "invalid_usage"):
                wire.aggregate(sse(text, changed))

    def test_input_order_and_originating_call_survive_three_formats(self):
        result = "工具输出"
        bodies = {
            "gemini": dict(generationConfig=dict(candidateCount=1, maxOutputTokens=512),
                           systemInstruction=dict(parts=[dict(text="s")]),
                           contents=[dict(role="user", parts=[dict(text="q")]),
                                     dict(role="model", parts=[dict(functionCall=dict(id="c", name="read", args={}))]),
                                     dict(role="user", parts=[dict(functionResponse=dict(id="c", name="read",
                                                                   response=dict(output=result)))])]),
            "anthropic": dict(model=MODEL, stream=True, system="s", messages=[
                dict(role="user", content="q"),
                dict(role="assistant", content=[dict(type="tool_use", id="c", name="read", input={})]),
                dict(role="user", content=[dict(type="tool_result", tool_use_id="c", content=result)])]),
            "openai-responses": dict(model=MODEL, stream=True, store=False, instructions="s", input=[
                dict(role="user", content=[dict(type="input_text", text="q")]),
                dict(type="function_call", call_id="c", name="read", arguments="{}"),
                dict(type="function_call_output", call_id="c", output=result)]),
        }
        converted = [wire.to_chat(k, v) for k, v in bodies.items()]
        self.assertEqual(converted[0], converted[1])
        self.assertEqual(converted[1], converted[2])
        self.assertEqual(converted[0]["messages"][-1], dict(role="tool", content=result, tool_call_id="c"))
        self.assertEqual(converted[0]["model"], MODEL)
        revoked = bodies["openai-responses"]
        revoked["input"][-1]["call_id"] = "wrong"
        with self.assertRaisesRegex(ValueError, "orphan_tool_result"):
            wire.to_chat("openai-responses", revoked)
        revoked["input"].pop()
        with self.assertRaisesRegex(ValueError, "incomplete_turn"):
            wire.to_chat("openai-responses", revoked)

    def test_connect_reader_rejects_truncation_and_unsupported_flags(self):
        for raw in (b"", b"2\r\n?", chunks(cursor.frame({}, True)),
                    chunks(struct.pack(">BI", 0, 4) + b"{}"), chunks(struct.pack(">BI", 0, 16777217))):
            with self.assertRaises(ValueError):
                cursor.Connect(SimpleNamespace(rfile=io.BytesIO(raw))).receive()

    def test_connect_usage_is_preserved_without_rounding(self):
        end = receipts()
        end["usage"].pop("prompt_tokens_details")
        end["usage"]["prompt_cache_hit_tokens"] = 7
        frames, count = cursor.Connect(None).reply(sse(event(dict(content="ok"), "stop"), end))
        self.assertEqual(count, 0)
        peer = cursor.Connect(SimpleNamespace(rfile=io.BytesIO(chunks(frames[:1], frames[1:]))))
        peer.receive()
        peer.receive()
        self.assertEqual(peer.receive()["interactionUpdate"]["turnEnded"],
                         dict(inputTokens="23", outputTokens=9, cacheReadTokens=7))


if __name__ == "__main__":
    unittest.main()
