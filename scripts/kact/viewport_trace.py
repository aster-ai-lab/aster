"""Diagnostic only. Observe the unchanged PTY grader without storing terminal contents."""
import argparse
from collections import Counter
from pathlib import Path
import sys

from candidate import dump
import client_trials
import live_tui
from toolchain import sha


def classify(rows):
    content = [row.strip() for row in rows if row.strip()]
    for i in reversed(range(len(content))):
        if not content[i].startswith("Worked for "):
            continue
        if not any(line.startswith("❯ ") for line in content[:i]):
            return "no_prompt"
        value = content[i-1]
        if value.startswith("❯ "):
            return "no_reply_line"
        return value if value in ("*", "•", "&amp;", "&") else "other"
    return "no_separator"


def trace(args):
    counts = {}
    last = {}

    def observe(frame, event, result):
        if event != "return" or frame.f_code is not live_tui.visible_answer.__code__:
            return
        caller = frame.f_back
        if caller.f_code is not live_tui.run.__code__:
            return
        row = caller.f_locals["row"]
        key = row["task"] + "/" + row["arm"]
        value = classify(frame.f_locals["rows"])
        counts.setdefault(key, Counter())[value] += 1
        last[key] = value

    args.client = "tui"
    args.anchor = None
    args.cases = ["code_zh-09", "formats-04"]
    args.size = [40, 146]
    args.seed = 20261222
    args.resume = False
    previous = sys.getprofile()
    sys.setprofile(observe)
    try:
        passed = client_trials.run(args)
    finally:
        sys.setprofile(previous)
    dump(args.out/"diagnostic.json", dict(schema="aster.k.viewport-trace.v1", diagnostic_only=True,
         observer=sha(Path(__file__)), seal=sha(args.out/"sealed.json"), frames=counts, last=last,
         all_passed=passed))
    return passed


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", action="store_true", required=True)
    for name in ("baseline", "candidate", "observer", "out"):
        parser.add_argument("--"+name, type=Path, required=True)
    if not trace(parser.parse_args()):
        raise SystemExit(1)
