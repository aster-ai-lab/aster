"""Measure the real TUI in a new PTY with an independently rendered screen.

The observer uses the shipped terminal tests' vt100 crate. No agent override or
test proxy. Correlate the final message with the completed turn's fact log.
"""
import fcntl
import json
import os
from pathlib import Path
import select
import struct
import subprocess
import tempfile
import termios
import time
import unicodedata

import kimi
from contracts import rust_options
from live_cli import answer_digests, metered, require, stop_client, verify_child
from paired_run import now, ms, fixture
from paired_tasks import grade
from toolchain import ROOT, EXE


def build_observer(anchor, target):
    opts = rust_options(anchor, "aster", dependencies={"vt100"})
    opts.remove("--test")
    require(sum(x.startswith("vt100=") for x in opts) == 1, "missing_vt100")
    subprocess.run([*opts, ROOT / "k/verification/tui/viewport.rs", "-o", target],
                   cwd=ROOT, check=True)


def observation(records, prompt):
    """Select only the answer within the single completed turn's cut."""
    require(all(type(r["seq"]) is int and r["seq"] == seq for seq, r in enumerate(records, 1)),
            "invalid_fact_sequence")
    messages = [r for r in records if r["type"] == "user.message"]
    require(len(messages) == 1 and messages[0]["payload"]["text"] == prompt, "prompt_binding")
    completed = [r for r in records if r["type"] == "turn.complete"]
    require(len(completed) == 1, "terminal_count")
    end = completed[0]
    finish = end["payload"]
    cut = finish["log_cut"]["seq"]
    require(finish["terminal"] == "narrative" and finish.get("forced_stop") is None and
            type(cut) is int and messages[0]["seq"] < cut == end["seq"] - 1, "unexpected_terminal")
    turn = [r for r in records if messages[0]["seq"] < r["seq"] <= cut]
    replies = [r["payload"] for r in turn if r["type"] == "model.turn"]
    require(replies and replies[-1]["kind"] == "text", "missing_final_text")
    inputs = [p.get("prompt_tokens") for p in replies]
    require(all(type(n) is int and n > 0 for n in inputs), "missing_prompt_usage")
    answer = replies[-1]["text"].strip()
    require(answer and "\n" not in answer and "\r" not in answer, "not_one_line")
    prepared = [r["payload"]["prepared"] for r in turn if r["type"] == "tool.prepared"]
    results = [r["payload"]["receipt"] for r in turn if r["type"] == "tool.result"]
    require(len(prepared) == len(results), "unfinished_tool")
    reads = []
    for call, receipt in zip(prepared, results, strict=True):
        require(call["identity"] == receipt["identity"] and call["tool_name"] == "read", "unexpected_tool")
        if receipt["outcome"] == "succeeded":
            info = json.loads(receipt["output"])
            require(info["kind"] == "aster.fact_tool_result" and not info["is_error"], "invalid_read_receipt")
            reads.extend(info["metadata"]["source_anchors"])
    return answer, reads, inputs


def facts(root, prompt):
    found = []
    for file in root.rglob("*.jsonl"):
        if file.is_symlink() or not file.is_file() or file.stat().st_size > 16 * 1024 * 1024:
            continue
        records = []
        try:
            with file.open(encoding="utf-8") as data:
                for line in data:
                    fact = json.loads(line)
                    if isinstance(fact, dict) and "type" in fact and type(fact.get("seq")) is int:
                        records.append(fact)
        except (OSError, json.JSONDecodeError, UnicodeDecodeError):
            continue  # append in progress, try the whole file again on next paint
        if any(f["type"] == "turn.complete" for f in records):
            found.append(records)
    require(len(found) <= 1, "ambiguous_session")
    return observation(found[0], prompt) if found else None


def visible_answer(rows, answer):
    # Accept only the last message directly above the elapsed-time separator.
    # No substring match: prompt, filenames, thoughts, suggestions and clock
    # cells can contain the same digit or letter as a short answer.
    content = [row.rstrip() for row in rows if row.strip()]
    for n in range(len(content) - 1, 0, -1):
        if content[n].strip().startswith("Worked for "):
            rendered = content[n - 1].strip()
            return (unicodedata.normalize("NFC", rendered) == unicodedata.normalize("NFC", answer)
                    and any(row.lstrip().startswith("❯ ") for row in content[:n - 1]))
    return False


def run(observer, client, task, row, size):
    with tempfile.TemporaryDirectory(prefix="aster-pty-") as tmp:
        root = Path(tmp).resolve()
        work, env = fixture(root, task, None)
        with metered(root, env, row, task["prompt"]) as (profile, meter):
            profile.update(TERM="xterm-256color", COLORTERM="truecolor")
            screen = bytearray()
            master, slave = os.openpty()
            start = now()
            try:
                fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", *size, 0, 0))
                proc = subprocess.Popen([client, "--no-alt-screen", "--model", kimi.SELECTED, task["prompt"]],
                                        stdin=slave, stdout=slave, stderr=slave, env=profile, cwd=work,
                                        start_new_session=True)
            except BaseException:
                os.close(master)
                raise
            finally:
                os.close(slave)

            def pump(seconds):
                end = time.monotonic() + seconds
                while time.monotonic() < end and proc.poll() is None:
                    if not select.select([master], [], [], min(.1, max(0., end - time.monotonic())))[0]:
                        continue
                    try:
                        block = os.read(master, 65536)
                    except OSError:
                        break
                    if not block:
                        break
                    require(len(screen) + len(block) <= 16 * 1024 * 1024, "pty_limit")
                    boundary = len(screen)
                    screen.extend(block)
                    for query, reply in ((b"\x1b[6n", b"\x1b[1;1R"), (b"\x1b[c", b"\x1b[?1;2c")):
                        for _ in range(screen.count(query, max(0, boundary - len(query) + 1))):
                            os.write(master, reply)

            try:
                received = None
                painted = -1
                row["child_verified"] = False
                next_check = 0
                while ms(start) < 120000 and proc.poll() is None:
                    pump(.12)
                    if not row["child_verified"] and ms(start) >= next_check:
                        row["child_verified"] = verify_child(proc.pid, client.with_name("aster-acp" + EXE))
                        next_check = ms(start) + 500
                    with meter.lock:
                        done = any(x["stream"] and x.get("finish") == "stop" for x in meter.rows)
                    if not done:
                        continue
                    if not received:
                        received = facts(root, task["prompt"])
                    if not received or painted == len(screen):
                        continue
                    answer, reads, inputs = received
                    row.update(answer_digests(answer))
                    row["read_sources"] = len(reads)
                    row["fact_prompt_tokens"] = inputs
                    painted = len(screen)
                    text = subprocess.check_output([observer, *map(str, size)], input=screen,
                                                   timeout=10, stderr=subprocess.DEVNULL).decode("utf-8")
                    if visible_answer(text.splitlines(), answer):
                        row["visible_ms"] = ms(start)
                        row["rendered_sha256"] = kimi.digest(text.encode())
                        break
                require(received is not None, "no_completed_fact")
                require(row["child_verified"], "wrong_companion")
                require("visible_ms" in row, "no_visible_answer")
                require(set(reads) == set(task["files"]), "wrong_read_sources")
                row.update(grade(task, answer, bool(reads)))
                # Wait for dependent, billable requests before asking the UI to exit.
                until = time.monotonic() + 12
                while time.monotonic() < until and proc.poll() is None:
                    pump(.20)
                    with meter.lock:
                        ready = all("model_ms" in item for item in meter.rows)
                    if ready and ms(start) - row["visible_ms"] >= 1500:
                        break
                for key, duration in [(b"\x15", .08), (b"\x03", .20), (b"\x03", 8)]:
                    if proc.poll() is None:
                        os.write(master, key)
                        pump(duration)
                require(proc.wait(timeout=5) == 0, "terminal_exit")
            finally:
                stop_client(proc)
                os.close(master)
                row.update(exit=proc.returncode, terminal_bytes=len(screen), rows=size[0], columns=size[1])
        require(row["fact_prompt_tokens"] == [x.get("input_tokens") for x in row["requests"]
                                              if x["stream"] and x.get("status") == 200],
                "fact_usage_mismatch")
        require(all((work / f).read_text(encoding="utf-8") == text for f, text in task["files"].items()),
                "input_changed")
        require(row["correct"], "wrong_visible_answer")
