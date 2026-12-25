"""Agent scheduling A/B at real stdio and HTTP boundaries with synthetic SSE.

A gate in the response stream keeps the first prompt active until the client
has seen a prefix, checked status and applied the chosen operation. Waiting
for the terminal event instead of a fixed sleep makes the cancel races testable.
"""
import argparse
from collections import Counter
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from itertools import product
import json
from pathlib import Path
import random
import tempfile
import threading
import time

from candidate import dump
from paired_report import distribution
from session_contracts import Peer
from tool_contracts import send
from toolchain import sha


ACTIONS = ("finish", "cancel", "queue", "cancel_queued", "drop_active", "stop_all", "pre_cancel", "foreign", "urgent")
QUEUED = ("queue", "cancel_queued", "drop_active", "stop_all", "urgent")
INTERRUPT = ("cancel", "drop_active", "stop_all", "urgent")
SEED = 951032
BATCH = 16


def cases():
    groups = list(product(("default", "auto", "yolo", "plan"), ("plain", "crlf", "comment", "split"),
                          ("ascii", "utf8", "quotes", "combining")))
    rnd = random.Random(SEED)
    rnd.shuffle(groups)
    seq = []
    for group in groups:
        order = list(ACTIONS)
        rnd.shuffle(order)
        seq.extend((action, *group) for action in order)
    return seq


@dataclass
class Scenario:
    number: int
    action: str
    mode: str
    framing: str
    shape: str
    release: threading.Event = field(default_factory=threading.Event)
    requests: list = field(default_factory=list)
    planning: int = 0

    def label(self, i):
        return f"p-{self.number:03d}.trial_{i}"

    def text(self, i):
        token = dict(ascii="apricot", utf8="梅花🌸", quotes='"x/y\\\\q"', combining="Cafe\u0301")[self.shape]
        return f"{i}-{token}-{self.number}"

    def frames(self, i):
        newline = "\r\n" if self.framing == "crlf" else "\n"
        sep = newline * 2

        def event(payload):
            return "data: " + json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + sep

        def fragment(delta, **kw):
            return event(dict(choices=[dict(index=0, delta=delta, **kw)]))

        content = self.text(i)
        start = fragment(dict(role="assistant", content=content[:2]))
        if self.framing == "comment":
            start = ": keep-alive" + sep + start
        end = fragment(dict(content=content[2:])) + fragment({}, finish_reason="stop")
        end += event(dict(choices=[], usage=dict(prompt_tokens=512+self.number+i,
                     completion_tokens=17+i, total_tokens=529+self.number+2*i,
                     prompt_tokens_details=dict(cached_tokens=256))))
        return start.encode(), (end + "data: [DONE]" + sep).encode()


class Loopback(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        size = int(self.headers.get("Content-Length", 0))
        if not 0 < size < 8388608 or self.path != "/v1/chat/completions":
            return self.send_error(400)
        body = json.loads(self.rfile.read(size))
        current = self.server.scenario
        # Plan mode may run a non-streaming classification before inference.
        # Give the original request back to the normal response path.
        if not body.get("stream") and not body.get("tools") and (
                "pre-analysis" in str(body["messages"][0]) or "execution_plan" in str(body["messages"])):
            current.planning += 1
            analysis = dict(intent="Chat", requires_planning=False, optimized_input="",
                            goal=dict(description="Answer the question", success_criteria=["Answer provided"]),
                            execution_plan=dict(complexity="Simple", steps=[
                                dict(id="step-1", description="Reply", success_criteria="Answer delivered")]))
            reply = dict(id="recorded", object="chat.completion",
                         choices=[dict(index=0, message=dict(role="assistant", content=json.dumps(analysis)),
                                       finish_reason="stop")],
                         usage=dict(prompt_tokens=330, completion_tokens=46, total_tokens=376))
            data = json.dumps(reply).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        # Out-of-band non-tool requests (such as a summary) never satisfy a
        # transcript assertion and never consume the active request's gate.
        if not body.get("tools") or not body.get("stream"):
            return self.send_error(400)
        message = next(m.get("content") for m in reversed(body["messages"]) if m["role"] == "user")
        matches = [n for n in (1, 2, 3) if current.label(n) in str(message)]
        if len(matches) != 1:
            return self.send_error(400)
        index = matches[0]
        current.requests.append(index)
        start, end = current.frames(index)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(start) + len(end)))
        self.end_headers()

        def emit(block):
            if current.framing == "split":
                for offset in range(0, len(block), 7):
                    self.wfile.write(block[offset:offset+7])
            else:
                self.wfile.write(block)
            self.wfile.flush()

        try:
            emit(start)
            if index == 1 and not current.release.wait(20):
                return
            emit(end)
        except (BrokenPipeError, ConnectionResetError):
            pass


class TerminalPeer(Peer):
    def __enter__(self):
        try:
            response = self.rpc("initialize", dict(protocolVersion=1, clientCapabilities={},
                                _meta={"aster/terminalMarkdown": True}))
            if "result" not in response:
                raise ValueError("initialization")
            return self
        except BaseException:
            self.close()
            raise


class Trace:
    def __init__(self, peer, spec, sid):
        self.peer = peer
        self.spec = spec
        self.sid = sid
        self.started = time.monotonic_ns()
        self.replies = {}
        self.completions = {}
        self.queued = False
        self.text = {i:"" for i in (1, 2, 3)}
        self.active = None
        self.seen = set()
        self.timeline = []
        self.errors = []
        self.observers = {}
        self.cancel_ms = None
        self.plan_events = []

    def stamp(self):
        return round((time.monotonic_ns() - self.started) / 1e6, 3)

    def check(self, condition, code):
        if not condition:
            self.errors.append(code)

    def start(self, index, urgent=False):
        label = self.spec.label(index)
        self.peer.request += 1
        key = self.peer.request
        text = f"Answer the recorded question {label} without tools."
        send(self.peer, dict(method="session/prompt", id=key, params=dict(
            sessionId=self.sid, prompt=[dict(type="text", text=text)],
            _meta=dict(promptId=label, asterExecutionObservation=1, sendNow=urgent))))
        return key

    def cancel(self, index):
        args = {} if index is None else {"_meta": {"promptId":self.spec.label(index)}}
        send(self.peer, dict(method="session/cancel", params=dict(sessionId=self.sid, **args)))

    def status(self, index, active=False):
        self.peer.request += 1
        key = self.peer.request
        label = self.spec.label(index)
        send(self.peer, dict(method="_aster/session/prompt_status/v1", id=key,
                             params=dict(sessionId=self.sid, promptId=label)))
        self.wait(lambda: key in self.replies)
        expected = dict(sessionState="running" if active else "idle", durableState=None,
                        activePromptId=label if active else None, completion=None)
        if not active:
            expected["completion"] = dict(sessionId=self.sid, promptId=label, stopReason=self.stop(index),
                                            agentResult=None, errorKind=None)
        self.check(self.replies[key].get("result") == expected, f"status_{index}_{active}")

    def stop(self, i):
        return "cancelled" if ((i == 1 and self.spec.action in INTERRUPT) or
                               (i == 2 and self.spec.action in ("cancel_queued", "pre_cancel"))) else "end_turn"

    def wait(self, ready):
        until = time.monotonic()+16
        while not ready():
            if time.monotonic() > until:
                raise TimeoutError
            packet = self.peer.messages.get(timeout=max(.05, until-time.monotonic()))
            if packet is None:
                raise EOFError
            self.process(packet)

    def process(self, pkt):
        if "id" in pkt:
            key = pkt["id"]
            if "method" in pkt:
                self.errors.append("unexpected_approval")
                send(self.peer, dict(id=key, error=dict(code=-32601, message="Not supported")))
                return
            self.check(key not in self.replies, "duplicate_reply")
            self.replies[key] = pkt
            return
        method = pkt["method"]
        params = pkt["params"]
        if method in ("__aster/execution/observe", "_aster/queue/changed",
                      "_aster/session/prompt_complete", "session/update"):
            self.check(params["sessionId"] == self.sid, "cross_session")
        if method == "__aster/execution/observe":
            label = params["promptId"]
            steps = self.observers.setdefault(label, [])
            self.check(params["coreSessionId"] == self.sid and params["sequence"] == len(steps)+1,
                       "observation_sequence")
            steps.append((params["kind"], params["turn"], params["status"]))
        elif method == "_aster/queue/changed":
            label = params.get("runningPromptId")
            entries = params.get("entries", [])
            if entries:
                self.queued = True
                valid = [([self.spec.label(2)], self.spec.label(1))]
                if self.spec.action == "urgent":
                    valid.extend([([self.spec.label(2), self.spec.label(3)], self.spec.label(1)),
                                  ([self.spec.label(2)], self.spec.label(3))])
                self.check(([e["id"] for e in entries], label) in valid and
                           [e["position"] for e in entries] == list(range(len(entries))), "wrong_queue")
            if label:
                self.active = next((i for i in self.text if self.spec.label(i) == label), None)
                self.check(self.active is not None, "unexpected_running")
                self.seen.add(self.active)
            self.timeline.append([label, len(entries), self.stamp()])
        elif method == "_aster/session/prompt_complete":
            label = params["promptId"]
            self.check(label not in self.completions, "duplicate_completion")
            self.completions[label] = params.get("stopReason")
        elif method == "session/update":
            update = params["update"]
            if update["sessionUpdate"] == "plan":
                self.plan_events.append(update["entries"])
            if update["sessionUpdate"] == "agent_message_chunk":
                token = update.get("content", {}).get("text", "")
                if token:
                    self.check(self.active is not None, "missing_active")
                    if self.active:
                        self.text[self.active] += token
                        label = params.get("_meta", {}).get("promptId")
                        self.check(label == self.spec.label(self.active), "wrong_chunk_owner")

    def inspect(self, i, key):
        label = self.spec.label(i)
        answer = self.replies[key].get("result", {})
        stop = self.stop(i)
        self.check(answer.get("stopReason") == stop, f"stop_{i}")
        self.check(answer.get("_meta", {}).get("promptId") in (None, label), f"identity_{i}")
        self.check(self.completions.get(label) == stop, f"completion_{i}")
        if i == 2 and stop == "cancelled":
            self.check(not self.text[i] and label not in self.observers, "pending_was_run")
            return
        self.check(i in self.seen, f"not_running_{i}")
        expected = self.spec.text(i)
        sequence = [("run-opened", None, None), ("model-turn-opened", 1, None), ("model-turn-closed", 1, None)]
        if stop == "cancelled":
            self.check(self.text[i] == expected[:2], "cancel_side_effect")
            sequence.append(("run-closed", None, "cancelled"))
        else:
            self.check(self.text[i] == expected, f"text_{i}")
            sequence.append(("run-closed", None, "completed"))
        self.check(self.observers.get(label) == sequence, f"observation_{i}")

    def run(self):
        spec = self.spec
        first = self.start(1)
        self.wait(lambda: self.text[1] or first in self.replies)
        self.check(self.text[1] == spec.text(1)[:2], "stream_prefix")
        self.status(1, active=True)
        action = spec.action
        if action in QUEUED:
            second = self.start(2)
            self.wait(lambda: self.queued or second in self.replies)
            self.check(self.queued, "queue_ack")
        if action in ("cancel_queued", "pre_cancel"):
            self.cancel(2)
            self.status(1, active=True)
        elif action == "foreign":
            self.cancel(8)
            self.status(1, active=True)
        elif action in INTERRUPT:
            t0 = self.stamp()
            if action == "urgent":
                third = self.start(3, urgent=True)
            else:
                self.cancel(None if action == "stop_all" else 1)
            self.wait(lambda: first in self.replies)
            self.cancel_ms = self.stamp() - t0
        spec.release.set()
        self.wait(lambda: first in self.replies)
        if action not in QUEUED:
            second = self.start(2)
        self.wait(lambda: second in self.replies)
        for i, key in [(1, first), (2, second)]:
            self.status(i)
            self.inspect(i, key)
        expected = [1, 2]
        if self.stop(2) == "cancelled":
            third = self.start(3)
            self.wait(lambda: third in self.replies)
            self.status(3)
            self.inspect(3, third)
            expected = [1, 3]
        elif action == "urgent":
            self.wait(lambda: third in self.replies)
            self.status(3)
            self.inspect(3, third)
            expected = [1, 3, 2]
        self.check(spec.requests == expected, "provider_calls")
        self.check(spec.planning == (len(expected) if spec.mode == "plan" else 0), "pre_analysis_count")
        advisory = [dict(content="Reply", priority="medium", status="pending", _meta=dict(id="step-1"))]
        self.check(self.plan_events == [advisory] * spec.planning, "advisory_projection")
        self.check(len(self.observers) == len(expected) and len(self.completions) == max(expected), "ledger_size")

    def row(self, arm):
        s = self.spec
        return dict(arm=arm, case=s.number, action=s.action, mode=s.mode, framing=s.framing, shape=s.shape,
                    ok=not self.errors, errors=self.errors, labels=self.completions, prompts=s.requests, planning=s.planning,
                    plans=self.plan_events, responses=self.text, observations=self.observers, timeline=self.timeline,
                    total_ms=self.stamp(), cancel_ms=self.cancel_ms)


def play(binary, server, arm, batch, offset):
    with tempfile.TemporaryDirectory() as tmp:
        acl = ('default_model="local/replay"\nproviders "local" { api_key="synthetic" '
               'base_url="http://127.0.0.1:%d/v1" models "replay" {} }\nmemory {llm_extraction=false}\n'
               % server.server_port)
        with TerminalPeer(binary, Path(tmp).resolve(), acl=acl) as peer:
            for index, params in enumerate(batch, offset):
                spec = server.scenario = Scenario(index, *params)
                sid = peer.rpc("session/new", dict(cwd=str(peer.workspace), mcpServers=[],
                               _meta={"permissionPosture":spec.mode}))["result"]["sessionId"]
                trace = Trace(peer, spec, sid)
                try:
                    trace.run()
                except BaseException:
                    print("INCOMPLETE", json.dumps(trace.row(arm), ensure_ascii=False), flush=True)
                    raise
                finally:
                    spec.release.set()
                yield trace.row(arm)


def metrics(records):
    return dict(total=len(records), passed=sum(r["ok"] for r in records),
                pre_analysis=sum(r["planning"] for r in records),
                plans=sum(len(r["plans"]) for r in records),
                actions=Counter(r["action"] for r in records),
                errors=Counter(f for r in records for f in r["errors"]),
                scenario_ms=distribution(r["total_ms"] for r in records),
                cancel_ms=distribution(r["cancel_ms"] for r in records if r["cancel_ms"] is not None))


def measure(binaries, out, size):
    out.mkdir(parents=True)

    def inputs():
        scripts = [Path(__file__), Path(__file__).with_name("session_contracts.py"),
                   Path(__file__).with_name("tool_contracts.py"), Path(__file__).with_name("paired_report.py")]
        return dict(arms={k:sha(v) for k,v in binaries.items()}, scripts={s.name:sha(s) for s in scripts})

    frozen = inputs()
    manifest = dict(schema="aster.k.agent-scheduling.v2", seed=SEED, batch=BATCH, cases=size,
                    live=False, release_eligible=False, **frozen)
    dump(out / "manifest.json", manifest)
    dataset = cases()[:size]
    raw = out / "trials.jsonl"
    rows = {"A":[], "B":[]}
    with ThreadingHTTPServer(("127.0.0.1", 0), Loopback) as server:
        server.scenario = None
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            with raw.open("x", encoding="utf8") as log:
                for start in range(0, size, BATCH):
                    for arm in ("AB" if start//BATCH % 2 == 0 else "BA"):
                        for row in play(binaries[arm], server, arm, dataset[start:start+BATCH], start):
                            rows[arm].append(row)
                            print(json.dumps(row, ensure_ascii=False, separators=(",", ":")), file=log, flush=True)
                            if not row["ok"]:
                                print(arm, row["case"], row["action"], row["errors"], flush=True)
                        print(arm, len(rows[arm]), "scenarios", flush=True)
        finally:
            server.shutdown()
            thread.join(timeout=5)
    if inputs() != frozen:
        raise ValueError("changed_test_inputs")
    differences = Counter()
    for a, b in zip(rows["A"], rows["B"], strict=True):
        for key in ("case", "action", "mode", "framing", "shape", "responses", "observations", "prompts", "labels"):
            if a[key] != b[key]:
                differences[key] += 1
    stats = {k:metrics(v) for k,v in rows.items()}
    passed = all(s["passed"] == size for s in stats.values()) and not differences
    dump(out / "report.json", dict(**manifest, trials=sha(raw), results=stats, differences=differences, passed=passed))
    return passed


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--baseline", type=Path, required=True)
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--size", type=int, choices=(9, 36, 144, len(cases())), default=len(cases()))
    args = parser.parse_args()
    raise SystemExit(int(not measure({"A":args.baseline.resolve(), "B":args.candidate.resolve()}, args.out, args.size)))
