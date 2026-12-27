"""Offline Cursor account replay with a loopback Connect peer and synthetic homes.

Three PTYs exercise the live TUI prompts. The workspace case drives the paired
ACP process and checks tool completion and disk bytes independently. It does
not execute the ignored Rust SDK test or attest to a real account.
"""
import argparse
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import select
import struct
import subprocess
import tempfile
import threading
import time
import uuid

from candidate import dump
from live_cli import require, stop_client, verify_child
from paired_run import Wire
from provider_cursor import CATALOG, RUN, Connect, frame
from tool_contracts import Spec, authorize
from toolchain import EXE, ROOT, sha
from tui_doctor import identify

if os.name == "posix":
    import fcntl
    import termios
    import tui_frames
    from tui_visual import observe


SELECTED = "live_tui_turn_returns_assistant_text"
NATIVE = "live_native_tui_auto_and_composer_return_assistant_text"
TOOLS = "live_cursor_tools_read_write_and_verify_actual_workspace_bytes"
CASES = {SELECTED: ("gpt-5.2",), NATIVE: ("auto", "composer-2.5"), TOOLS: ("gpt-5.2",)}
MODELS = {"auto": "Auto", "composer-2.5": "Composer 2.5", "gpt-5.2": "GPT-5.2"}
QUESTION = "Reply with the one word obtained by joining p and ong. Do not use tools."
COPY = ("Use only read and write. First read input.txt. Copy its exact bytes to output.txt "
        "using write, then finish. Do not run commands or delegate.")
TOKEN = "cursor-offline-fixture"
EMAIL = "cursor-fixture@example.invalid"
SOURCE = ROOT / "crates/code/acp/tests/cursor_account_tui_e2e.rs"
SIZE = (40, 120)


def fixture(root, port, model):
    home, account, work = root / "home", root / "cursor", root / "workspace"
    for directory in (home, account, work, home / ".aster"):
        directory.mkdir()
    (work / "sentinel.txt").write_bytes(b"unchanged")
    config = root / "config.acl"
    config.write_text(f'import_accounts = ["cursor"]\ndefault_model = "cursor/{model}"\n', encoding="utf-8")
    dump(account / "cli-config.json", dict(authInfo=dict(email=EMAIL, authId="fixture", userId="fixture"),
                                           privacyCache=dict(ghostMode=False)))
    catalog, token = account / "models.txt", account / "token"
    catalog.write_text("Available models\n\nauto - Auto (current, default)\n"
                       "composer-2.5 - Composer 2.5\ngpt-5.2 - GPT-5.2\n", encoding="utf-8")
    token.write_bytes(TOKEN.encode())
    env = dict(PATH=os.defpath, HOME=str(home), USERPROFILE=str(home), TMPDIR=str(root),
               ASTER_HOME=str(home / ".aster"), ASTER_CONFIG=str(config),
               ASTER_CURSOR_HOME=str(account), ASTER_CURSOR_TOKEN_FILE=str(token),
               ASTER_CURSOR_MODELS_FILE=str(catalog), CURSOR_API_ENDPOINT=f"http://127.0.0.1:{port}",
               ASTER_DISABLE_GROK_ACCOUNT="1", ASTER_DISABLE_CODEX_ACCOUNT="1",
               ASTER_DISABLE_QUARK_ACCOUNT="1", GROK_MANAGED_CONFIG="0",
               TERM="xterm-256color", LANG="en_US.UTF-8")
    return work, env


def validate_run(run, model, prompt, step, marker):
    require(run["modelDetails"]["modelId"] == run["requestedModel"]["modelId"] == model, "wrong model")
    action = run["action"]["userMessageAction"]
    message = action["userMessage"]
    context = action["requestContext"]
    require(message["mode"] == "ASK" and not context["webSearchEnabled"] and not context["webFetchEnabled"],
            "unexpected execution mode")
    body = json.loads(message["text"].split("\n", 1)[1])
    history = body["messages"]
    user = [part for item in history if item["role"] == "user" for part in item["content"]]
    tools = run["mcpTools"]["mcpTools"]
    if not tools:
        # Title, memory and follow-up inference use the same endpoint as the actual turn.
        require(len(history) == 1 and len(user) == 1 and user[0]["type"] == "text", "background history")
        text = user[0]["text"]
        if (body["system"].startswith("You are tasked with generating the session title.") and
                text == f"<user_query>\n{prompt}\n</user_query>"):
            return [], '{"session_title":"Local Cursor account test conversation"}', []
        if body["system"].startswith('Return one JSON object with an "items" array.'):
            data = json.loads(text)
            require(data["user"] == prompt and data["assistant"] == ("copied" if prompt == COPY else "pong"),
                    "memory input")
            return [], '{"items":[]}', []
        if (body["system"].startswith("Suggest optional follow-up questions about a completed coding task.") and
                text == f"Completed user request:\n{prompt}\n\nFinal assistant answer:\npong"):
            return [], '{"primary":"What comes next?","alternatives":[]}', []
        raise ValueError("unexpected background request")
    require([p["text"] for p in user if p["type"] == "text"] == [prompt], "changed user request")
    require(step <= (2 if prompt == COPY else 0), "extra generation")
    require({"read", "write"} <= {t["name"] for t in tools if t["providerIdentifier"] == "aster"
                                  and t["toolName"] == t["name"]}, "missing native MCP tools")
    results = [p for p in user if p["type"] == "tool_result"]
    calls = [p for item in history if item["role"] == "assistant" for p in item["content"]
             if p["type"] == "tool_use"]
    require(len(results) == len(calls) == step and [p["name"] for p in calls] == ["read", "write"][:step]
            and all(c["id"] == r["tool_use_id"] and not r.get("is_error") for c, r in zip(calls, results)),
            "tool history")
    exits = []
    for result in results:
        prefix, sep, code = result["content"].split("\n", 1)[0].partition(": ")
        require(prefix == "Tool exit code" and sep and code == "0", "tool exit code")
        exits.append(int(code))
    if step:
        require(marker.rstrip("\n") in results[0]["content"], "missing input bytes in read result")
    return tools, None, exits


class Cursor(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def do_POST(self):
        self.close_connection = True
        self.connection.settimeout(15)
        peer = self.server
        try:
            require(self.headers.get("Authorization") == f"Bearer {TOKEN}", "account binding")
            if self.path == CATALOG:
                size = int(self.headers.get("Content-Length", "0"))
                require(0 < size <= 4096 and json.loads(self.rfile.read(size)) == {"customModelIds": []},
                        "catalog request")
                body = json.dumps(dict(models=[dict(modelId=k, displayName=v) for k, v in MODELS.items()])).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            require(self.path == RUN and self.headers.get("Content-Type") == "application/connect+json"
                    and self.headers.get("Connect-Protocol-Version") == "1"
                    and self.headers.get("Transfer-Encoding", "").lower() == "chunked", "invalid Connect request")
            wire = Connect(self)
            step = len(peer.runs)
            run = wire.receive()["runRequest"]
            tools, background, exits = validate_run(run, peer.model, peer.prompt, step, peer.marker)
            if tools:
                wire.metadata(tools)
            wire.send(dict(interactionUpdate=dict(stepStarted={})))
            if tools and step < len(peer.calls):
                name, args = peer.calls[step]
                packets = [dict(interactionUpdate=dict(toolRequestsListed=dict(callCount=1))),
                            dict(execServerMessage=dict(id=4, execId=name, mcpArgs=dict(
                                providerIdentifier="aster", toolName=name, args=args)))]
            else:
                name = background or ("copied" if peer.calls else "pong")
                packets = [dict(interactionUpdate=dict(textDelta=dict(text=name))),
                            dict(interactionUpdate=dict(turnEnded=dict(inputTokens="30", outputTokens=2)))]
            if tools:
                peer.runs.append(name)
                peer.requests.append(hashlib.sha256(json.dumps(run, sort_keys=True).encode()).hexdigest())
                peer.exits[:] = exits
            wire.finish(b"".join(frame(packet) for packet in packets))
        except Exception as exc:
            peer.errors.append(str(exc) if type(exc) is ValueError else type(exc).__name__)
            self.connection.close()


def terminal(client, work, env, observer, model, row):
    master, slave = os.openpty()
    proc = None
    data = bytearray()
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", *SIZE, 0, 0))
        proc = subprocess.Popen([client, "--cwd", work], cwd=work, env=env, stdin=slave, stdout=slave,
                                stderr=slave, start_new_session=True)

        def wait(ready, seconds):
            deadline = time.monotonic() + seconds
            while time.monotonic() < deadline and proc.poll() is None:
                if not select.select([master], [], [], .1)[0]:
                    continue
                offset = len(data)
                data.extend(os.read(master, 65536))
                require(len(data) <= 8 * 1024 * 1024, "oversize PTY")
                for _ in range(data.count(b"\x1b[6n", max(0, offset - 3))):
                    os.write(master, b"\x1b[12;1R")
                if data.rfind(b"\x1b[?2026h") > data.rfind(b"\x1b[?2026l"):
                    continue
                screen = observe(observer, data, *SIZE)
                lines = ["".join(c["text"] or " " for c in r["cells"] if not c["continuation"]).strip()
                         for r in screen["rows"]]
                text = "\n".join(lines)
                require(not any(s in text for s in (TOKEN, EMAIL, "eyJ")), "account on screen")
                if "Do you trust the contents of this directory" in text:
                    os.write(master, b"y")
                    time.sleep(.2)
                    continue
                if ready(text, lines):
                    return text
            raise ValueError("PTY timeout or early exit")

        # Record a raw model id as a failed label, while still testing the actual turn.
        first = wait(lambda text, _: "cursor ·" in text or f"cursor/{model}" in text, 45)
        row["cursor_label"] = "cursor ·" in first
        if not row["cursor_label"]:
            row["faults"].append("missing Cursor label")
        require(verify_child(proc.pid, client.with_name("aster-acp" + EXE)), "ACP child")
        row["child_verified"] = True
        keys = b"\x15" + QUESTION.encode() + b"\r"
        require(os.write(master, keys) == len(keys), "short PTY write")
        wait(lambda text, _: "pong" in text, 90)
        row["answer"] = "pong"
    finally:
        if proc is not None:
            stop_client(proc)
        os.close(master)
        os.close(slave)


class ToolWire(Wire):
    def process(self, event, when):
        params = event.get("params", {})
        if event.get("method") == "session/request_permission":
            require(params["sessionId"] == self.session, "permission session")
            tool = params["toolCall"]
            name = tool["title"].lower()
            require(name in self.allowed and name not in self.grants, "unexpected permission")
            decision = authorize(Spec("copy", name, self.allowed[name], approvals=1), tool, [])
            require(decision == "allow-once", "different tool arguments")
            self.grants.add(name)
            self.send(dict(id=event["id"], result=dict(outcome=dict(outcome="selected", optionId=decision))))
            return
        super().process(event, when)
        update = params.get("update", {})
        if update.get("sessionUpdate") == "tool_call":
            require(not self.pending and update["toolCallId"] not in self.ends, "overlapping or duplicate tools")
            self.pending = update["toolCallId"]
        if update.get("sessionUpdate") == "tool_call_update" and update.get("status") in ("completed", "failed"):
            require(self.pending == update["toolCallId"] and update["status"] == "completed", "failed tool")
            output = update.get("rawOutput")
            if isinstance(output, dict):
                for field in ("exit_code", "exitCode"):
                    require(output.get(field, 0) == 0, "nonzero tool exit")
            self.ends.append(self.pending)
            self.pending = None


def copy_files(agent, work, env, peer, row):
    (work / "input.txt").write_bytes(peer.marker.encode())
    proc = subprocess.Popen([agent, "--cwd", work], cwd=work, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, start_new_session=True)
    wire = ToolWire(proc, {}, 240)
    wire.allowed, wire.grants, wire.ends, wire.pending = dict(peer.calls), set(), [], None
    try:
        init, _ = wire.call("initialize", dict(protocolVersion=1, clientCapabilities={}))
        require(init["protocolVersion"] == 1 and init["_meta"]["asterCode"], "ACP handshake")
        opened, _ = wire.call("session/new", dict(cwd=str(work), mcpServers=[]))
        wire.session = opened["sessionId"]
        require(opened["models"]["currentModelId"] == "cursor/gpt-5.2", "session model")
        result, _ = wire.call("session/prompt", dict(sessionId=wire.session, prompt=[dict(type="text", text=COPY)]))
        require(result["stopReason"] == "end_turn" and "".join(wire.text) == "copied", "missing final answer")
        row["tools"] = [wire.calls[k]["name"].lower() for k in wire.ends]
        require(row["tools"] == ["read", "write"] and not wire.pending, "tool order")
        require((work / "output.txt").read_bytes() == (work / "input.txt").read_bytes() == peer.marker.encode(),
                "workspace byte mismatch")
        row["bytes_verified"] = True
        row["output_sha256"] = sha(work / "output.txt")
        proc.stdin.close()
        require(proc.wait(timeout=10) == 0, "ACP exit")
    finally:
        stop_client(proc)
        wire.reader.join(timeout=5)
        proc.stdin.close()
        proc.stdout.close()


def trial(client, case, model, observer, marker):
    row = dict(faults=[], runs=[], request_sha256=[], exit_codes=[])
    with tempfile.TemporaryDirectory(prefix="Cursor 终端 ") as folder, \
            ThreadingHTTPServer(("127.0.0.1", 0), Cursor) as peer:
        work, env = fixture(Path(folder).resolve(), peer.server_port, model)
        peer.prompt, peer.model, peer.marker = COPY if case == TOOLS else QUESTION, model, marker
        peer.runs, peer.errors = row["runs"], row["faults"]
        peer.requests, peer.exits = row["request_sha256"], row["exit_codes"]
        peer.calls = [("read", dict(file_path="input.txt")),
                      ("write", dict(file_path="output.txt", content=marker))] if case == TOOLS else []
        threading.Thread(target=peer.serve_forever, args=(.02,), daemon=True).start()
        try:
            if case == TOOLS:
                copy_files(client.with_name("aster-acp" + EXE), work, env, peer, row)
            else:
                terminal(client, work, env, observer, model, row)
            require((work / "sentinel.txt").read_bytes() == b"unchanged", "sentinel")
            row["sentinel_unchanged"] = True
        except (OSError, ValueError, KeyError, RuntimeError, subprocess.SubprocessError) as exc:
            row["faults"].append(str(exc) if type(exc) is ValueError else type(exc).__name__)
        finally:
            peer.shutdown()
        if peer.runs != (["read", "write", "copied"] if case == TOOLS else ["pong"]):
            row["faults"].append("generation sequence")
    return row


def coverage(rows):
    expected = [(case, model) for case, models in CASES.items() for model in models]
    require([(r["case"], r["model"]) for r in rows] == expected, "incomplete Cursor matrix")
    return {case: all(not r["differences"] for r in rows if r["case"] == case) for case in CASES}


def manifest(arms, anchor):
    require(set(arms) == {"A", "B"} and arms["A"] != arms["B"], "Expected distinct pairs")
    sources = ["scripts/kact/" + name + ".py" for name in (
        "provider_cursor", "provider_wire", "paired_run", "live_cli", "tool_contracts", "tui_doctor",
        "tui_visual", "tui_frames", "contracts")]
    return dict(schema="aster.k.tui-cursor.v1", arms=arms, cases={k: list(v) for k, v in CASES.items()},
                size=list(SIZE), script=sha(Path(__file__)), source=sha(SOURCE), anchor=sha(anchor),
                observer=sha(ROOT / "k/verification/tui/frames.rs"), files={p: sha(ROOT / p) for p in sources},
                scope=__doc__, release_eligible=False)


def differences(case, arms):
    require(set(arms) == {"A", "B"}, "Incomplete Cursor arms")
    expected = ["read", "write", "copied"] if case == TOOLS else ["pong"]
    changed = []
    for arm in "AB":
        row = arms[arm]
        requests = row.get("request_sha256", [])
        ok = (row.get("faults") == [] and row.get("sentinel_unchanged") is True
              and row.get("runs") == expected and len(requests) == len(expected)
              and all(len(bytes.fromhex(digest)) == 32 for digest in requests))
        if case == TOOLS:
            ok = (ok and row.get("tools") == ["read", "write"] and row.get("exit_codes") == [0, 0]
                  and row.get("bytes_verified") is True and len(bytes.fromhex(row.get("output_sha256", ""))) == 32)
        else:
            ok = (ok and row.get("child_verified") is True and row.get("cursor_label") is True
                  and row.get("answer") == "pong" and row.get("exit_codes") == [])
        if not ok:
            changed.append(arm + "-contract")
    # The request carries fresh conversation, message and tool call ids.
    left, right = ({k: v for k, v in arms[arm].items() if k != "request_sha256"} for arm in "AB")
    if left != right:
        changed.append("observations")
    return changed


def summarize(root):
    rows = [json.loads(line) for line in (root / "trials.jsonl").read_bytes().splitlines()]
    cases = coverage(rows)
    for row in rows:
        require(row["differences"] == differences(row["case"], row["arms"]), "Cursor assertions changed")
    failed = sum(bool(r["differences"]) for r in rows)
    return dict(manifest=sha(root / "manifest.json"), trials=sha(root / "trials.jsonl"),
                total=len(rows), passed=len(rows) - failed, different=failed, cases=cases, release_eligible=False)


def check(root, arms, anchor):
    require(json.loads((root / "manifest.json").read_bytes()) == manifest(arms, anchor), "Stale Cursor replay inputs")
    result = summarize(root)
    require(result == json.loads((root / "report.json").read_bytes()), "Changed Cursor replay evidence")
    return result["passed"] == 4 and all(result["cases"].values())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("baseline", "candidate", "anchor", "out"):
        parser.add_argument("--" + key, required=True, type=Path)
    args = parser.parse_args()
    require(os.name == "posix", "POSIX PTY required")
    source = SOURCE.read_text(encoding="utf-8")
    require(all(f"fn {case}()" in source for case in CASES) and QUESTION in source and COPY in source, "live test drift")
    clients = {a: (path / ("aster" + EXE)).resolve(strict=True)
               for a, path in (("A", args.baseline), ("B", args.candidate))}
    arms = {a: identify(c) for a, c in clients.items()}
    args.out.mkdir(mode=0o700, parents=True)
    with tempfile.TemporaryDirectory() as tmp:
        observer = Path(tmp) / "frames"
        tui_frames.build_observer(args.anchor.resolve(), observer)
        dump(args.out / "manifest.json", manifest(arms, args.anchor))
        with (args.out / "trials.jsonl").open("x", encoding="utf-8", newline="\n") as log:
            for case, models in CASES.items():
                for model in models:
                    marker = f"cursor-tools-{uuid.uuid4()}\n"
                    results = {a: trial(c, case, model, observer, marker) for a, c in clients.items()}
                    changed = differences(case, results)
                    row = dict(case=case, model=model, arms=results, differences=changed)
                    log.write(json.dumps(row) + "\n")
                    log.flush()
                    print(case, model, changed, flush=True)
    require(arms == {a: identify(c) for a, c in clients.items()}, "pair changed during replay")
    dump(args.out / "report.json", summarize(args.out))
    if not check(args.out, arms, args.anchor):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
