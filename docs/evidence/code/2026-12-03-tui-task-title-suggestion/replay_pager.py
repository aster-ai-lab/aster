"""Native PTY receipt for task title rendering and composer suggestion acceptance."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
CHROME = Path(__file__).resolve().parent.parent / "2026-12-03-tui-workspace-chrome/chrome_replay.py"
spec = importlib.util.spec_from_file_location("chrome", CHROME)
chrome = importlib.util.module_from_spec(spec)
spec.loader.exec_module(chrome)

TITLE = "Verify queue recovery"
SETTLED_TITLE = "Review the settled recovery test"
SUGGESTION = "Validate the focused recovery test?"
MODES = {"fullscreen": "fullscreen", "inline": "no-alt-screen", "minimal": "minimal"}

class Fixture(chrome.ChromeFixture):
    def reply(self, payload):
        tools = {tool.get("function", {}).get("name") for tool in (payload.get("tools") or [])}
        system = " ".join(str(m.get("content")) for m in payload["messages"] if m["role"] in ("system", "developer"))
        if "session_title" in tools:
            self.calls.append("title")
            return "session_title", {"session_title": TITLE}, "metadata-title"
        if "You suggest optional next questions" in system:
            self.calls.append("suggestion")
            schema = payload.get("response_format", {}).get("json_schema", {})
            assert "Completed user request:" in str(payload["messages"]), payload
            reply = {"primary": SUGGESTION, "alternatives": []}
            if "task_follow_up_suggestions" in tools:
                return "task_follow_up_suggestions", reply, "metadata-suggestion"
            if "submit_structured_response" in tools:
                return "submit_structured_response", reply, "metadata-suggestion"
            assert schema.get("name") in (None, "task_follow_up_suggestions"), schema
            return json.dumps(reply)
        return super().reply(payload)

def osc_titles(tui):
    tui.source.flush()
    ansi = Path(tui.source.name).read_bytes()
    return [value.decode("utf-8") for value in re.findall(rb"\x1b\]0;([^\x07\x1b]*)(?:\x07|\x1b\\)", ansi)]

def run(args, mode):
    with tempfile.TemporaryDirectory(prefix=f"metadata-{mode}-") as directory:
        d = Path(directory)
        with Fixture(d, args.pair) as fixture:
            if args.proxy:
                source = Path(__file__).with_name("proxy.py").read_text(encoding="utf-8")
                proxy = d / "proxy"
                proxy.write_text("#!" + sys.executable + "\n" + source, encoding="utf-8")
                proxy.chmod(0o700)
                fixture.env["ASTER_METADATA_REAL_ACP"] = str(fixture.acp)
                fixture.env["ASTER_ACP_AGENT_BIN"] = str(proxy)
            with chrome.Tui(fixture, args.vt, MODES[mode], args.output / mode) as tui:
                tui.resize(*args.size)
                tui.wait("startup", lambda frame: "Type a message" in frame or "/help" in frame)
                tui.keys(b"\x1b[200~Check retry settlement and verification.\x1b[201~")
                tui.wait("draft", lambda frame: "Check retry settlement" in frame)
                tui.keys(b"\r")
                tui.wait("running", lambda _: fixture.holding.is_set())
                if args.observe:
                    time.sleep(.5)
                    running = tui.pump(.1)
                else:
                    running = tui.wait(
                        "running-title",
                        lambda _: any(TITLE in title for title in osc_titles(tui)),
                        8,
                    )
                running_titles = osc_titles(tui)
                tui.save("running", running)
                running_header = TITLE in running
                running_osc = any(TITLE in title for title in running_titles)
                fixture.finished.set()
                tui.wait("settled", lambda frame: "CHROME-COMPLETE" in frame)
                try:
                    ready = tui.wait("suggestion", lambda frame: SUGGESTION in frame, 6)
                except AssertionError:
                    if not args.observe:
                        raise
                    ready = tui.pump(.1)
                idle_title = SETTLED_TITLE if args.proxy else TITLE
                settled_osc = f"{idle_title} - aster" in osc_titles(tui)[len(running_titles):]
                hint = "tab accept" if mode == "minimal" else "accept suggestion"
                accept_hint = hint in ready
                group = {
                    "running_header": running_header,
                    "running_osc": running_osc,
                    "idle_title": idle_title in ready,
                    "idle_osc": settled_osc,
                    "suggestion": SUGGESTION in ready,
                    "accept_hint": accept_hint,
                }
                print(f"{mode} {args.size} {group} calls={fixture.calls}", flush=True)
                (args.output / f"{mode}-osc.txt").write_text("\n".join(osc_titles(tui)) + "\n", encoding="utf-8")
                if args.observe:
                    return
                assert group["running_osc"] and group["idle_osc"], (group, osc_titles(tui))
                assert group["idle_title"], ready
                assert mode == "minimal" or group["running_header"], running
                assert group["suggestion"] and group["accept_hint"], ready
                tui.keys({"tab": b"\t", "right": b"\x1b[C", "escape": b"\x1b"}[args.accept_key])
                if args.accept_key == "escape":
                    tui.wait("dismissed", lambda frame: SUGGESTION not in frame and hint not in frame)
                else:
                    tui.wait("accepted", lambda frame: SUGGESTION in frame and hint not in frame)
                    tui.keys(b"x")
                    tui.wait("edited", lambda frame: SUGGESTION + "x" in frame)
                assert fixture.calls.count("ordinary") == 1, fixture.calls
                assert not fixture.handlers, fixture.handlers
                if not args.proxy:
                    assert fixture.calls.count("title") == fixture.calls.count("suggestion") == 1, fixture.calls
            if args.cold:
                cold_resume(args, d, fixture, mode)

def cold_resume(args, directory, fixture, mode):
    calls = list(fixture.calls)
    fixture.env["ASTER_METADATA_REAL_CLI"] = str(fixture.cli)
    fixture.env["ASTER_METADATA_RESUME"] = TITLE
    launcher = directory / "resume-aster"
    launcher.write_text(
        '#!/bin/sh\nexec "$ASTER_METADATA_REAL_CLI" "$@" --resume "$ASTER_METADATA_RESUME"\n',
        encoding="utf-8",
    )
    launcher.chmod(0o700)
    fixture.cli = launcher
    with chrome.Tui(fixture, args.vt, MODES[mode], args.output / f"{mode}-cold") as tui:
        tui.resize(*args.size)
        tui.wait("restored", lambda frame: TITLE in frame and "CHROME-COMPLETE" in frame, 15)
        assert any(TITLE in title for title in osc_titles(tui)), osc_titles(tui)
        assert fixture.calls == calls, fixture.calls
        print(f"{mode} cold --resume by generated title retained the prior answer and opened no new request", flush=True)

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--pair", type=Path, required=True)
    parser.add_argument("--vt", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--modes", nargs="+", choices=MODES, default=list(MODES))
    parser.add_argument("--size", type=int, nargs=2, default=(96, 28))
    parser.add_argument("--accept-key", choices=("tab", "right", "escape"), default="tab")
    parser.add_argument("--proxy", action="store_true")
    parser.add_argument("--observe", action="store_true")
    parser.add_argument("--cold", action="store_true")
    args = parser.parse_args()
    if args.cold and (args.proxy or args.observe or args.accept_key != "escape"):
        parser.error("--cold requires real ACP and --accept-key escape")
    args.pair = args.pair.resolve()
    args.vt = args.vt.resolve()
    args.output.mkdir(parents=True, exist_ok=True)
    stamps = {}
    for executable in ("aster", "aster-acp"):
        stamps[executable] = subprocess.check_output(
            [args.pair / executable, "--build-id"], text=True, timeout=10,
        ).strip()
        print(executable, stamps[executable], flush=True)
    assert stamps["aster"] == stamps["aster-acp"], stamps
    for mode in args.modes:
        run(args, mode)

if __name__ == "__main__":
    main()
