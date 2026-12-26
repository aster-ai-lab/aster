"""Run 100 dependent turns over K ACP in one isolated, reloadable session."""
import argparse
from contextlib import ExitStack
from http.server import ThreadingHTTPServer
import json
from pathlib import Path
import secrets
import tempfile
from threading import Thread
import time

from k_bombadil_terminal import Provider, check, save, sha
from session_contracts import Peer
from tool_contracts import send


TURNS, INTERRUPTION = 100, 60


def verify_history(s, messages):
    # Accept the host's normalized call IDs, but never a second receipt, a
    # missing prefix, a changed value, or a result bound to an unrelated call.
    rows = iter(m for m in messages if m["role"] != "system")
    ids, values = [], []
    for i, prompt in enumerate(s.prompts, 1):
        user = next(rows)
        check(user["role"] == "user" and user["content"] == prompt, f"user {i} changed")
        if i in s.bonuses and (i < s.turn or messages[-1]["role"] == "tool"):
            call, result = next(rows), next(rows)
            fn, = call["tool_calls"]
            check(call["role"] == "assistant" and fn["function"]["name"] == "read"
                  and json.loads(fn["function"]["arguments"]) == {"file_path": "bonus.txt"}, "wrong tool")
            check(result["role"] == "tool" and fn["id"] == result["tool_call_id"] and fn["id"]
                  and fn["id"] not in ids, "missing or duplicate receipt")
            ids.append(fn["id"])
            # Fresh observations include the exit status. Rehydrated reads omit it.
            content = result["content"].removeprefix("Tool exit code: 0\n")
            line, value = content.splitlines()[0].split("\t")
            check(line.strip() == "1", "missing first file line")
            value = int(value)
            check(value == s.bonuses[i], f"wrong file result at {i}")
            values.append(value)
        if i < s.turn:
            answer = next(rows)
            check(answer["role"] == "assistant" and answer["content"] == s.answers[i-1], f"reply {i} changed")
    check(next(rows, None) is None and ids[:len(s.ids)] == s.ids, "extra row or changed receipt ID")
    s.ids = ids
    return values


class Ledger(Provider):
    def do_POST(self):
        s = self.server
        try:
            n = int(self.headers["Content-Length"])
            check(self.path == "/v1/chat/completions" and 0 < n <= 4194304, "unexpected request")
            data = json.loads(self.rfile.read(n))
            check(data["model"] == "ledger", "wrong model")
            if not data.get("stream"):
                s.auxiliary += 1
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                title = json.dumps(dict(session_title="Running ledger"))
                message = dict(role="assistant", content=title)
                self.wfile.write(json.dumps(dict(choices=[dict(message=message, finish_reason="stop")])).encode())
                return
            check(any(t["function"]["name"] == "read" for t in data["tools"]), "missing read")
            messages = data["messages"]
            values = verify_history(s, messages)
            i, role = s.turn, messages[-1]["role"]
            s.requests.append(dict(turn=i, users=len(s.prompts), reads=len(values), last=role))
            if i == INTERRUPTION and role == "tool" and not s.interrupted:
                s.interrupted = True
                self.send_error(400, "Injected interruption after successful file read")
                return
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            if role == "user" and i in s.bonuses:
                self.call("read", file_path="bonus.txt")
                return self.event({}, "tool_calls")
            # The loopback provider recomputes the entire ledger from the
            # actual model context. The independent grader uses running totals.
            changes = [int(m["content"].split()[1]) for m in messages if m["role"] == "user"]
            self.event(dict(content=f"余额 {sum(changes)+sum(values)}"))
            self.event({}, "stop")
        except Exception as error:
            s.errors.append(f"{type(error).__name__} {error}")
            self.send_error(400, "Fixture failed")


def prompt(peer, sid, s, *, resume=False):
    params = dict(sessionId=sid, prompt=[dict(type="text", text="" if resume else s.prompts[-1])])
    if resume:
        params["_meta"] = {"aster/resumeInterruptedTurn": True}
    peer.request += 1
    send(peer, dict(id=peer.request, method="session/prompt", params=params))
    chunks, started, completed = [], [], []
    while True:
        packet = peer.messages.get(timeout=40)
        check(packet is not None, "ACP disconnected")
        if packet.get("method") == "session/update":
            check(packet["params"]["sessionId"] == sid, "mixed session")
            update = packet["params"]["update"]
            kind = update["sessionUpdate"]
            if kind == "agent_message_chunk":
                chunks.append(update["content"]["text"])
            if kind == "tool_call":
                started.append(update["toolCallId"])
            if kind == "tool_call_update" and update.get("status") == "completed":
                completed.append(update["toolCallId"])
        elif "id" in packet:
            check(packet["id"] == peer.request and "method" not in packet, "unexpected RPC")
            break
    check(not s.errors, str(s.errors))
    check(started == completed and len(started) == int(s.turn in s.bonuses and not resume), "wrong tool count")
    if s.turn == INTERRUPTION and not resume:
        check(s.interrupted and "error" in packet and not chunks, "expected failed response")
        return
    check(packet["result"]["stopReason"] == "end_turn", "unexpected terminal state")
    check("".join(chunks) == s.answers[-1], f"wrong response at {s.turn}")


def audit_log(path, s):
    rows = [json.loads(line) for line in path.read_bytes().splitlines()]
    check([r["seq"] for r in rows] == list(range(1, len(rows)+1)), "broken sequence")
    def payloads(kind):
        return [r["payload"] for r in rows if r["type"] == kind]
    check([r["text"] for r in payloads("user.message")] == s.prompts, "persisted users")
    check([r["text"] for r in payloads("model.turn") if r["kind"] == "text"] == s.answers, "persisted answers")
    check([r["call"]["id"] for r in payloads("model.turn") if r["kind"] == "tool"] == s.ids, "persisted calls")
    receipts = payloads("tool.result")
    check([r["toolCallId"] for r in receipts] == s.ids and all(r["ok"] for r in receipts), "persisted results")
    check(len(payloads("tool.prepared")) == len(receipts) == TURNS//10, "replayed tool")
    completed = payloads("turn.complete")
    check(len(completed) == TURNS and all(r["terminal"] == "narrative" and not r["forced_stop"]
                                         for r in completed), "incomplete turns")
    return dict(records=len(rows), users=len(s.prompts), replies=len(s.answers), reads=len(receipts),
                completed=len(completed), sha256=sha(path))


def run(binary, root, s):
    acl = ('default_model="local/ledger"\nimport_accounts = []\nmemory { llm_extraction=false }\n'
           f'providers "local" {{ api_key="synthetic" base_url="http://127.0.0.1:{s.server_port}/v1" '
           'models "ledger" {} }\n')
    s.requests, s.errors, s.prompts, s.answers, s.ids = [], [], [], [], []
    s.bonuses, s.auxiliary, s.interrupted = {}, 0, False
    restarts, receipts = [], []
    with ExitStack() as stack:
        def connect():
            return stack.enter_context(Peer(binary, root, acl=acl))

        peer = connect()
        session = dict(cwd=str(peer.workspace), mcpServers=[])
        sid = peer.rpc("session/new", session)["result"]["sessionId"]
        note = peer.workspace / "bonus.txt"

        def reload(turn, interrupted=False):
            stack.close()
            log, = root.rglob(sid+".jsonl")
            original = log.read_bytes()
            client = connect()
            loaded = client.rpc("session/load", dict(session, sessionId=sid))["result"]
            check(bool(loaded.get("_meta", {}).get("interruptedTurnResumable")) == interrupted, "resume flag")
            check(log.read_bytes() == original, "reload rewrote history")
            restarts.append(dict(turn=turn, interrupted=interrupted, checkpoint=sha(log)))
            return client

        balance = 0
        for i in range(1, TURNS+1):
            started = time.monotonic()
            s.turn = i
            value = secrets.randbelow(2001)-1000
            balance += value
            if i % 10 == 0:
                bonus = 100000 + secrets.randbelow(900000)
                note.write_text(str(bonus), encoding="utf-8")
                s.bonuses[i] = bonus
                balance += bonus
            suffix = " 并加上 bonus.txt 的数值" if i in s.bonuses else ""
            s.prompts.append(f"变动 {value} 第{i}轮{suffix}")
            s.answers.append(f"余额 {balance}")
            prompt(peer, sid, s)
            if i == INTERRUPTION:
                note.write_text("already-read", encoding="utf-8")
                peer = reload(i, interrupted=True)
                prompt(peer, sid, s, resume=True)
                check(note.read_text(encoding="utf-8") == "already-read", "input changed")
            if i % 25 == 0:
                peer = reload(i)
            receipts.append(dict(turn=i, delta=value, bonus=s.bonuses.get(i), balance=balance,
                                 duration_ms=round((time.monotonic()-started)*1000, 2)))
            if i % 10 == 0:
                print("PASS", i, "turns", len(s.ids), "reads", len(restarts), "reloads", flush=True)
    log, = root.rglob(sid+".jsonl")
    check(not s.errors and len(s.requests) == TURNS + len(s.ids) + 1, "unexpected model calls")
    check(len(list(root.rglob("session.json"))) == 1, "unexpected session count")
    return dict(journal=audit_log(log, s), reloads=restarts, interruption=dict(turn=INTERRUPTION, status=400,
                resumed=True, repeated_reads=0), streaming_requests=len(s.requests), auxiliary=s.auxiliary,
                balance=balance), dict(turns=receipts, requests=s.requests)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pair", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    pair = args.pair.resolve(strict=True)
    meta = json.loads((pair.parent/"pair.json").read_bytes())
    check(meta["schema"] == "aster.k.tui-pair.v1" and meta["binaries"] ==
          {name:sha(pair/name) for name in ("aster", "aster-acp")}, "unmatched pair")
    out = args.out.resolve()
    out.mkdir(parents=True, mode=0o700, exist_ok=True)
    check(not (out/"summary.json").exists() and not (out/"turns.json").exists(), "use fresh output")
    started = time.monotonic()
    with tempfile.TemporaryDirectory(prefix="K 长程 ", dir=out) as temp, \
            ThreadingHTTPServer(("127.0.0.1", 0), Ledger) as server:
        thread = Thread(target=server.serve_forever, args=(.02,))
        thread.start()
        try:
            report, turns = run(pair/"aster-acp", Path(temp), server)
        finally:
            server.shutdown()
            thread.join()
    check(sha(pair/"aster-acp") == meta["binaries"]["aster-acp"], "candidate changed")
    save(out/"turns.json", turns)
    save(out/"summary.json", dict(schema="aster.k.long-session.v1", build_id=meta["build_id"],
        target=meta["target"], binaries=meta["binaries"], runner=sha(Path(__file__)), live=False,
        elapsed_seconds=round(time.monotonic()-started, 3), evidence=sha(out/"turns.json"), **report))
    print("PASS", report["journal"])


if __name__ == "__main__":
    main()
