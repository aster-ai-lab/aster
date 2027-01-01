"""Cold local ACP commands. The only configured provider is an unused loopback port."""
import argparse
import json
from pathlib import Path
import tempfile

from candidate import dump
from session_contracts import Peer
from toolchain import sha


TOOLS = ("Skill ask_user ask_user_form background bash batch code_diagnostics code_navigation "
         "code_symbols download edit generate_object get_task_output git kill_task ls output_check "
         "patch program read scope_close scope_next scope_open search task update_plan web_fetch web_search write").split()


def cases(sid):
    yield "/history", "Messages: 0\nTokens:   0\nSession:  " + sid[:8]
    yield "/compact", "Compacting context... (0 messages, 0 tokens)"
    yield "/compact keep the public names", "Compacting context... (0 messages, 0 tokens)"
    yield "/cost", ("Session: " + sid[:8] + "\nModel:   unused/disabled\n"
                    "Tokens:  0 prompt, 0 completion, 0 total\nCache:   not reported by the provider\n"
                    "Results: 0 tool results, 0 bytes; 0 repeated (0 bytes)")
    yield "/tools", "Tools: 29 total\n\nBuiltin (29):\n  • " + "\n  • ".join(TOOLS)
    yield "/mcp", "No MCP servers connected.\n\nMCP servers:\n  (no MCP servers configured for this session)\n"
    yield "/help", (
        "Available commands:\n"
        "  /clear - Clear model context and keep saved chat history\n"
        "  /compact - Manually trigger context compaction\n"
        "  /cost - Show token usage and estimated cost\n"
        "  /dream - Consolidate memory now (merge observations into topics)\n"
        "  /flush - Save this session's memory to disk now\n"
        "  /goal <objective> | status | pause | resume | clear - Set, pause, resume, or clear a durable goal\n"
        "  /help - List available commands\n"
        "  /history - Show conversation stats\n"
        "  /mcp - List connected MCP servers and their tools\n"
        "  /memory remember <text> | list [query] | next <cursor> [query] | read <id> | delete <id> <revision> - Inspect and manage stored memories\n"
        "  /model [provider/model] - Show or switch the current model\n"
        "  /tasks [stop <task-id>] - Inspect background tasks or stop a task\n"
        "  /tools - List registered tools"
    )
    yield "/memory", "Stored memories: 0\n\n"
    yield "/tasks", "No background tasks."
    yield "/tasks stop", "Usage: /tasks [stop <task-id>]"
    yield "/tasks\tstop\tforeign", "task is not running, is not cancellable, or does not belong to this session"
    yield "/model", "Current model: unused/disabled"
    yield "/model\tinvalid", "Usage: /model provider/model (e.g., /model anthropic/claude-sonnet-4-20250514)"
    yield "/model unused/other", "Switching model to: unused/other"
    yield "/model", "Current model: unused/disabled"
    for name in ("flush", "dream", "unknown", "无命令"):
        yield " /" + name + "  first /tmp/test", "Unknown command: /" + name + "\nType /help for available commands."
    yield "/clear", "Cleared 0 messages from model context. Saved chat history is retained."


def prompt(peer, sid, command):
    peer.request += 1
    body = dict(jsonrpc="2.0", id=peer.request, method="session/prompt",
                params=dict(sessionId=sid, prompt=[dict(type="text", text=command)]))
    peer.proc.stdin.write(json.dumps(body).encode() + b"\n")
    peer.proc.stdin.flush()
    chunks = []
    while True:
        event = peer.messages.get(timeout=15)
        if event is None:
            raise EOFError("command")
        if event.get("id") == peer.request:
            error = event.get("error")
            if error:
                return error.get("code"), error.get("data")
            result = event["result"]
            if result.get("_meta", {}).get("usage", {}).get("modelCalls", 0):
                raise ValueError("unexpected_model_call")
            return result["stopReason"], "".join(chunks)
        update = event.get("params", {}).get("update", {})
        if update.get("sessionUpdate") == "agent_message_chunk":
            chunks.append(update["content"]["text"])
        if update.get("sessionUpdate") in ("tool_call", "tool_call_update"):
            raise ValueError("unexpected_tool")


def run(binary):
    rows = []
    with tempfile.TemporaryDirectory(prefix="k-local-") as root, Peer(binary, Path(root).resolve()) as peer:
        sid = peer.rpc("session/new", dict(cwd=str(peer.workspace), mcpServers=[]))["result"]["sessionId"]
        for command, wanted in cases(sid):
            expected_stop = -32602 if command.startswith(("/tasks ", "/tasks\t")) else "end_turn"
            code, actual = prompt(peer, sid, command)
            row = dict(command=command, code=code, passed=(expected_stop, wanted) == (code, actual))
            if not row["passed"]:
                row.update(expected=wanted, actual=actual)
            rows.append(row)
    return rows


def compare(baseline, candidate, out):
    out.mkdir(mode=0o700, parents=True, exist_ok=False)
    arms = dict(A=baseline.resolve(strict=True), B=candidate.resolve(strict=True))
    before = {a: sha(path) for a, path in arms.items()}
    if len(set(before.values())) < 2:
        raise ValueError("identical_arms")
    runs = {a: run(path) for a, path in arms.items()}
    if before != {a: sha(path) for a, path in arms.items()}:
        raise ValueError("changed_arms")
    failed = [(arm, row["command"]) for arm, rows in runs.items() for row in rows if not row["passed"]]
    dump(out/"report.json", dict(schema="aster.k.local-commands.v1", arms=before, live=False,
                                  pairs=len(runs["A"]), failures=failed, trials=runs))
    print(len(runs["A"]), "pairs", failed)
    return not failed


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    for arg in ("baseline", "candidate", "out"):
        parser.add_argument("--" + arg, type=Path, required=True)
    raise SystemExit(0 if compare(**vars(parser.parse_args())) else 1)
