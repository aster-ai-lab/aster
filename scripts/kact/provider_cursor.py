"""Local Connect test peer. No account data or workspace access."""
import json
import struct

from kimi import MODEL, MAX_BYTES
from live_cli import require
from provider_wire import encoded, to_chat, aggregate, cache_read


RUN = "/agent.v1.AgentService/Run"
CATALOG = "/agent.v1.AgentService/GetUsableModels"


def frame(data, terminal=False):
    raw = encoded(data).encode()
    return struct.pack(">BI", 2 if terminal else 0, len(raw)) + raw


class Connect:
    def __init__(self, handler):
        self.handler = handler
        self.pending = bytearray()
        self.sent = False

    def receive(self):
        while True:
            if len(self.pending) >= 5:
                flags, size = struct.unpack_from(">BI", self.pending)
                require(flags == 0 and 2 <= size <= 16*1024*1024, "bad_client_envelope")
                if len(self.pending) >= size + 5:
                    payload = bytes(self.pending[5:size+5])
                    del self.pending[:size+5]
                    return json.loads(payload)
            stream = self.handler.rfile
            line = stream.readline(80)
            require(line.endswith(b"\r\n"), "incomplete_upload")
            length = int(line.split(b";")[0], 16)
            require(0 < length <= MAX_BYTES, "invalid_chunk")
            payload = stream.read(length)
            require(len(payload) == length and stream.read(2) == b"\r\n", "bad_chunk")
            self.pending.extend(payload)

    def send(self, packet, terminal=False):
        h = self.handler
        if not self.sent:
            h.send_response(200)
            h.send_header("Content-Type", "application/connect+json")
            h.send_header("Transfer-Encoding", "chunked")
            h.send_header("Connection", "close")
            h.end_headers()
            self.sent = True
        content = frame(packet, terminal)
        # Deliberately split both the envelope and its JSON across chunks.
        for part in (content[:2], content[2:6], content[6:]):
            if part:
                h.wfile.write(b"%x\r\n" % len(part) + part + b"\r\n")
        h.wfile.flush()

    def metadata(self, definitions):
        self.send({"kvServerMessage": {"id": 1, "setBlobArgs": {"blobId": "k", "blobData": "dGVzdA=="}}})
        require(self.receive() == {"kvClientMessage": {"id": 1, "setBlobResult": {}}}, "blob_ack")
        self.send({"kvServerMessage": {"getBlobArgs": {"blobId": "k"}}})
        require(self.receive() == {"kvClientMessage": {"id": 0, "getBlobResult": {"blobData": "dGVzdA=="}}},
                "blob_value")
        self.send({"execServerMessage": {"id": 2, "execId": "ctx", "requestContextArgs": {}}})
        context = self.receive()["execClientMessage"]
        flags = context["requestContextResult"]["success"]["requestContext"]
        require(context["id"] == 2 and context["execId"] == "ctx" and flags["envInfoComplete"]
                and not flags["webFetchEnabled"] and not flags["webSearchEnabled"], "context")
        self.send({"execServerMessage": {"id": 3, "execId": "tools",
                                         "mcpStateExecArgs": {"serverIdentifiers": ["aster"]}}})
        catalog = self.receive()["execClientMessage"]
        services = catalog["mcpStateExecResult"]["success"]["servers"]
        require(catalog["id"] == 3 and catalog["execId"] == "tools" and len(services) == 1 and
                services[0]["serverIdentifier"] == "aster" and services[0]["tools"] == definitions, "catalog")

    def request(self, evidence):
        headers = self.handler.headers
        require(headers.get("Connect-Protocol-Version") == "1" and
                headers.get("Content-Type") == "application/connect+json" and
                headers.get("Transfer-Encoding", "").lower() == "chunked", "duplex_required")
        run = self.receive()["runRequest"]
        require(run["modelDetails"]["modelId"] == MODEL and run["requestedModel"]["modelId"] == MODEL, "wrong_model")
        action = run["action"]["userMessageAction"]
        require(action["userMessage"]["mode"] == "ASK" and not action["requestContext"]["webFetchEnabled"]
                and not action["requestContext"]["webSearchEnabled"],
                "unexpected_native_execution")
        prompt = action["userMessage"]["text"]
        start = prompt.index("\n{")
        body = json.loads(prompt[start+1:])
        definitions = run["mcpTools"]["mcpTools"]
        tools = []
        for f in definitions:
            require(f["providerIdentifier"] == "aster" and f["toolName"] == f["name"], "invalid_tool")
            tools.append(dict(name=f["name"], description=f["description"], input_schema=json.loads(f["inputSchemaJson"])))
        projected = to_chat("anthropic", dict(model=MODEL, stream=True, system=body["system"],
                                                messages=body["messages"], tools=tools))
        self.metadata(definitions)
        evidence["duplex_round_trips"] = 4
        return encoded(run).encode(), projected

    def reply(self, raw):
        text, calls, usage = aggregate(raw)
        packets = [dict(interactionUpdate=dict(stepStarted={}))]
        for piece in text:
            packets.append(dict(interactionUpdate=dict(textDelta=dict(text=piece))))
        if calls:
            packets.append(dict(interactionUpdate=dict(toolRequestsListed=dict(callCount=len(calls)))))
            for i, c in enumerate(calls):
                packets.append(dict(execServerMessage=dict(id=4+i, execId=c["id"], mcpArgs=dict(
                    providerIdentifier="aster", toolName=c["name"], args=json.loads(c["arguments"])))))
        else:
            counts = dict(inputTokens=str(usage["prompt_tokens"]), outputTokens=usage["completion_tokens"])
            if (cache := cache_read(usage)) is not None:
                counts["cacheReadTokens"] = cache
            packets.append(dict(interactionUpdate=dict(turnEnded=counts)))
        return b"".join(frame(p) for p in packets), len(calls)

    def finish(self, frames):
        self.handler.wfile.write(b"%x\r\n" % len(frames) + frames + b"\r\n0\r\n\r\n")
        self.handler.wfile.flush()
