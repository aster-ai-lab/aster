#!/usr/bin/env python3
"""Page-by-page and component-by-component Bombadil v0.9.0 LTL suite for Aster TUI (S1-S4)."""

from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/kact"))

import k_bombadil_terminal as base  # noqa: E402

ESC = base.ESC
UP = base.UP
DOWN = "\x1b[B"
TAB = "\t"
CANCEL = base.CANCEL
WELCOME = base.WELCOME
READY = base.READY
step = base.step
done = base.done


def matrix_suites() -> dict[str, dict[str, list[dict]]]:
    """Return S1-S4 page/component Bombadil scenarios covering aster_tui."""
    s1 = {
        "s1-welcome-and-resize": [
            step("welcome visible", "", WELCOME, resize=True),
            step("hello turn", "StillHere\r", WELCOME),
            step("resize transcript", "", "StillOK", READY, resize=True),
            done("StillOK"),
        ],
        "s1-themes-dark-light-contrast": [
            step("open theme picker", "/theme\r", WELCOME),
            step("pick light theme", DOWN + "\r", "Color theme", "Dark", "Light"),
            step("reopen theme", "/theme\r", "Theme Light"),
            step("pick contrast theme", DOWN + DOWN + "\r", "Color theme", "High contrast"),
            step("reopen theme restore dark", "/theme\r", "Theme High contrast"),
            step("pick dark theme", UP + UP + "\r", "Color theme", "Dark"),
            step("exit cleanly", "/exit\r", "Theme Dark"),
        ],
    }

    s2 = {
        "s2-chat-editor-unicode-paste": base.scenarios()["editor"],
        "s2-queue-edit-reorder": base.scenarios()["queue-order"],
        "s2-scroll-and-resize": base.scenarios()["scroll"],
    }

    s3 = {
        "s3-file-picker-at": [
            step("open @ file picker", "@", WELCOME),
            step("dismiss file picker", ESC, "probe.txt"),
            step("clear draft", CANCEL, "@"),
            step("exit cleanly", "/exit\r", WELCOME),
        ],
        "s3-model-picker": [
            step("open /model picker", "/model\r", WELCOME),
            step("close model picker", ESC, "← → provider", "local/fixture"),
            step("clear /model draft", CANCEL, "/model", absent=("← → provider",)),
            step("exit cleanly", "/exit\r", WELCOME),
        ],
        "s3-permission-allow-and-reject": base.scenarios()["permission-navigation"],
    }

    s4 = {
        "s4-help-commands-shortcuts": [
            step("open /help", "/help\r", WELCOME),
            step("switch to shortcuts", TAB, "Commands", "/session-info"),
            step("close help", ESC, "Keyboard shortcuts"),
            step("exit cleanly", "/exit\r", WELCOME),
        ],
        "s4-settings-and-usage": [
            step("open /settings", "/settings\r", WELCOME),
            step("close settings", ESC, "Session settings", "Color theme"),
            step("open /usage", "/usage\r", WELCOME, absent=("Session settings",)),
            step("exit after inline usage", "/exit\r", "Tokens:", "local/fixture", READY),
        ],
        "s4-doctor-tutorial-guides-release": [
            step("open /doctor", "/doctor\r", WELCOME),
            step("close doctor", ESC, "Doctor"),
            step("open /tutorial", "/tutorial\r", WELCOME, absent=("Doctor",)),
            step("close tutorial", ESC, "Quick start"),
            step("open /guides", "/guides\r", WELCOME, absent=("Quick start",)),
            step("close guides", ESC, "How-to guides"),
            step("open /release-notes", "/release-notes\r", WELCOME, absent=("How-to guides",)),
            step("close release", ESC, "Release"),
            step("exit cleanly", "/exit\r", WELCOME),
        ],
        "s4-panels-plan-providers-roles-privacy-login-feedback": [
            step("open /view-plan", "/view-plan\r", WELCOME),
            step("close plan", ESC, "Current plan"),
            step("open /config", "/config\r", WELCOME, absent=("Current plan",)),
            step("close providers", ESC, "Providers"),
            step("open /agents", "/agents\r", WELCOME, absent=("Providers",)),
            step("close roles", ESC, "Esc"),
            step("open /privacy", "/privacy\r", WELCOME),
            step("close privacy", ESC, "Privacy"),
            step("open /login", "/login\r", WELCOME, absent=("Privacy",)),
            step("close login", ESC, "Aster sign-in"),
            step("open /feedback", "/feedback\r", WELCOME, absent=("Aster sign-in",)),
            step("close feedback", ESC, "Feedback"),
            step("exit cleanly", "/exit\r", WELCOME),
        ],
        "s4-panels-announcements-burst-init-voice-import": [
            step("open /announcements", "/announcements\r", WELCOME),
            step("close announcements", ESC, "Announcements"),
            step("open /gboom", "/gboom\r", WELCOME, absent=("Announcements",)),
            step("close burst", ESC, "Esc"),
            step("open /init", "/init\r", WELCOME),
            step("close init", ESC, "Preview AGENTS.md"),
            step("open /import-claude", "/import-claude\r", WELCOME, absent=("Preview AGENTS.md",)),
            step("close import-claude", ESC, "Import"),
            step("exit cleanly", "/exit\r", WELCOME),
        ],
    }

    return {"s1": s1, "s2": s2, "s3": s3, "s4": s4}


def audit_matrix_case(binary: Path, plan: list[dict], case: str, target: Path) -> dict:
    """Audit Bombadil trace for LTL health, noRawEscapeLeak, step coverage, and clean exit."""
    import re
    import subprocess
    import tempfile

    trace = target / "trace.bin"
    record = json.loads((target / "run.json").read_text(encoding="utf-8"))
    base.check(not record.get("errors"), f"provider errors: {record.get('errors')}")
    base.check(record.get("agent") and record.get("exit") == 0, f"missing ACP child or driver failed: exit={record.get('exit')}")

    steps: list[str] = []
    prev = None
    count = 0
    with tempfile.TemporaryFile() as errors, subprocess.Popen(
        [binary, "trace", "--json", trace],
        env=dict(base.os.environ, RUST_LOG="warn"),
        stdout=subprocess.PIPE,
        stderr=errors,
    ) as reader:
        try:
            for line in reader.stdout:
                row = json.loads(line)
                base.check("metadata" in row and row["index"] == count, "non-contiguous trace state")
                count += 1
                m = row["metadata"]
                view = next(s["value"] for s in m["snapshots"] if s["name"] == "ui")
                base.check(
                    not m["violations"] and view["cursorOK"] and view.get("noRawEscapeLeak", True) and not view["failed"],
                    f"LTL violation on {case}: violations={m['violations']} cursorOK={view['cursorOK']} noRawEscapeLeak={view.get('noRawEscapeLeak')} failed={view['failed']}",
                )
                action = m["action"]
                if action not in (None, "Wait", {"Wait": {}}):
                    base.check(prev and len(steps) < len(plan), "unexpected input")
                    st = plan[len(steps)]
                    if st["resize"]:
                        size = action["Resize"]["size"]
                        base.check(
                            size["rows"] == view["rows"] and size["columns"] == view["columns"],
                            "resize mismatch",
                        )
                    else:
                        keys = action["TypeText"]["text"]
                        base.check(re.fullmatch(st["keys"], keys), f"key mismatch on {st['name']}")
                    steps.append(st["name"])
                prev = view
        finally:
            reader.stdout.close()
            reader.wait(timeout=20)
        base.check(not reader.returncode and not errors.tell(), "trace reader failed")
    base.check(steps == [s["name"] for s in plan], f"missing steps after {steps[-1:]}; done={steps}")
    base.check(prev and prev["exit"] == {"code": 0, "signal": None}, f"no clean terminal exit: {prev['exit'] if prev else None}")
    return {"case": case, "states": count, "steps": steps, "requests": len(record.get("requests", []))}


def main() -> int:
    parser = argparse.ArgumentParser(description="Run Bombadil S1-S4 Aster TUI page/component matrix")
    parser.add_argument("--pair", type=Path, required=True, help="Directory containing paired aster and aster-acp binaries")
    parser.add_argument("--binary", type=Path, default=ROOT / "target/k-bombadil/v0.9.0/bombadil-aarch64-darwin")
    parser.add_argument("--suite", default="all", help="Comma-separated suites: s1,s2,s3,s4 or all")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--seconds", type=int, default=35)
    parser.add_argument("--hold", type=float, default=3.0)
    args = parser.parse_args()

    args.pair = args.pair.resolve()
    args.out = args.out.resolve()
    args.out.mkdir(parents=True, exist_ok=True)
    suites = matrix_suites()
    selected = list(suites.keys()) if args.suite == "all" else [s.strip() for s in args.suite.split(",") if s.strip()]

    results = []
    passed = 0
    failed = 0
    for sname in selected:
        for cname, steps in suites[sname].items():
            t0 = time.monotonic()
            case_dir = args.out / cname
            if case_dir.exists():
                import shutil
                shutil.rmtree(case_dir)
            try:
                base.run(args.binary, args.pair, steps, cname, case_dir, args.seconds, args.hold)
                row = audit_matrix_case(args.binary, steps, cname, case_dir)
                results.append({"suite": sname, "case": cname, "status": "pass", "elapsed_s": round(time.monotonic() - t0, 2), "detail": row})
                passed += 1
                print(f"[PASS] {sname}/{cname} ({time.monotonic() - t0:.1f}s, {row['states']} states)", flush=True)
            except Exception as exc:
                results.append({"suite": sname, "case": cname, "status": "fail", "elapsed_s": round(time.monotonic() - t0, 2), "error": str(exc)})
                failed += 1
                print(f"[FAIL] {sname}/{cname}: {exc}", flush=True)

    summary = {"passed": passed, "failed": failed, "total": passed + failed, "results": results}
    (args.out / "matrix_report.json").write_text(json.dumps(summary, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"\nBombadil TUI Matrix Summary: {passed}/{passed + failed} passed, {failed} failed", flush=True)
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
