"""Record native PTY screen content and styled cells around a live Goal prompt."""
import argparse
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import threading

sys.dont_write_bytecode = True
parser = argparse.ArgumentParser()
parser.add_argument("repo", type=Path)
parser.add_argument("pair", type=Path)
parser.add_argument("vt", type=Path)
parser.add_argument("output", type=Path)
parser.add_argument("--compact", action="store_true")
parser.add_argument("--expect", choices=("release", "updated", "restored"), required=True)
parser.add_argument("--check-goal-collapse", action="store_true")
parser.add_argument("--goal-status-label", default="Goal active")
args = parser.parse_args()
args.output.mkdir(parents=True, exist_ok=True)

def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module

evidence = args.repo / "docs/evidence/code"
chrome = load("chrome", evidence / "2026-12-03-tui-workspace-chrome/chrome_replay.py")
terminal = load("goal", evidence / "2026-12-02-tui-recovery-acceptance/terminal_replay.py")
chrome.SIZES = [(140, 42), (68, 18), (68, 16), (68, 14), (140, 42)]

class GoalFixture(chrome.ChromeFixture):
    def __init__(self, directory, pair):
        super().__init__(directory, pair)
        self.server.child_started = threading.Event()
        self.server.release_child = threading.Event()

    def handler(self):
        return terminal.Fixture

    def __exit__(self, *args):
        self.server.release_child.set()
        super().__exit__(*args)

def paste(tui, text):
    tui.keys(b'\x1b[200~' + text.encode() + b'\x1b[201~')

def record(tui, name, frame, draft=False):
    tui.save(name, frame)
    header, *rows = frame.splitlines()
    result = {"cursor": header, "rows": tui.rows}
    required_markers = ["[stop]", "Σ", "Enter:queue" if draft else "shortcuts"]
    for marker in required_markers:
        assert any(marker in line for line in rows), (name, marker, frame)
    for kind, markers in {
        "bubble": ("/goal", terminal.OBJECTIVE),
        "composer": (("多行输入" if draft else "Queue a follow-up"),),
    }.items():
        hits = [i for i, line in enumerate(rows) if all(marker in line for marker in markers)]
        if len(hits) != 1:
            result[kind] = {"rows_found": hits}
            continue
        line_y = hits[0]
        entries = []
        for y in range(max(0, line_y - 2), min(tui.rows, line_y + 3)):
            tui.vt(f"cell {y} {tui.cols // 2}\n")
            entries.append({"row": y, "text": rows[y], "probe": tui.reader.stdout.readline().decode().strip()})
        result[kind] = {"row": line_y, "neighbors": entries}
    return result

def check_goal_collapse(tui):
    status = args.goal_status_label
    task = terminal.FIRST_STEP

    def verify_state(frame, collapsed):
        header = "\n".join(frame.splitlines()[1:4])
        assert status in header and frame.count(status) == 1, frame
        assert (status + " 0/2" in header) == collapsed, frame
        assert (task in frame) != collapsed, frame
        assert "已完成 0/2 项。" not in frame, frame
        if status == "Goal active":
            assert "目标进行中" not in frame, frame
        assert "Queue a follow-up" in frame and "[stop]" in frame, frame

    expanded = tui.pump(.5)
    verify_state(expanded, False)
    tui.save("goal-tasks-expanded-wide", expanded)
    tui.keys(b'\x14')
    tui.wait("goal-tasks-focused", lambda frame: "h:toggle done" in frame)
    tui.keys(b'\x14')
    collapsed = tui.wait("goal-tasks-collapsed-wide", lambda frame: status + " 0/2" in frame)
    verify_state(collapsed, True)
    narrow = tui.resize(68, 18)
    verify_state(narrow, True)
    tui.save("goal-tasks-collapsed-narrow", narrow)
    tui.resize(140, 42)
    tui.keys(b'\x14')
    expanded = tui.wait("goal-tasks-restored-wide", lambda frame: task in frame)
    verify_state(expanded, False)
    print("PASS Ctrl+T Goal progress moves to the status bar across resize and back", flush=True)

with tempfile.TemporaryDirectory(prefix="aster-live-goal-insets-") as directory:
    with GoalFixture(Path(directory), args.pair) as fixture:
        ids = [subprocess.check_output([binary, "--build-id"], env=fixture.env, text=True).strip()
               for binary in (fixture.cli, fixture.acp)]
        assert ids[0] == ids[1], ids
        frames = {}
        with chrome.Tui(fixture, args.vt, "fullscreen", args.output / "fullscreen") as tui:
            tui.wait("startup", lambda screen: "Type a message" in screen)
            if args.compact:
                tui.submit("/compact-mode")
                config = Path(fixture.env["ASTER_HOME"]) / "config.toml"
                tui.wait("compact", lambda _: config.exists() and "compact_mode = true" in config.read_text(encoding="utf-8"))
            tui.submit("/goal " + terminal.OBJECTIVE)
            first = tui.wait("goal-start", lambda screen: "Allow task?" in screen or fixture.server.child_started.is_set())
            if "Allow task?" in first:
                tui.keys(b'\r')
            tui.wait("live-goal", lambda screen: "Tasks" in screen and "Queue a follow-up" in screen and fixture.server.child_started.is_set())
            for i, (cols, rows) in enumerate(chrome.SIZES):
                name = f"empty-{i}-{cols}x{rows}"
                frames[name] = record(tui, name, tui.resize(cols, rows))
            if args.check_goal_collapse:
                check_goal_collapse(tui)
            tui.keys(b'\t')
            frames["empty-scrollback-wide"] = record(tui, "empty-scrollback-wide", tui.pump(.6))
            tui.keys(b' ')
            paste(tui, "多行输入")
            tui.keys(b'\x1b\r')
            paste(tui, "保留第二行")
            frame = tui.wait("draft-ready", lambda screen: "多行输入" in screen and "保留第二行" in screen)
            frames["draft-wide"] = record(tui, "draft-wide", frame, draft=True)
            frames["draft-narrow"] = record(tui, "draft-narrow", tui.resize(68, 18), draft=True)
        content = json.dumps({"build_id": ids[0], "compact": args.compact, "frames": frames}, ensure_ascii=False, indent=2)
        (args.output / "checks.json").write_text(content + "\n", encoding="utf-8")
        def expect_band(frame, part, above, below):
            sample = frames[frame][part]
            assert "row" in sample, (frame, part, sample)
            styles = {
                row["row"] - sample["row"]: row["probe"].split(' "', 1)[0]
                for row in sample["neighbors"]
            }
            color = styles[0]
            for step in range(1, 3):
                if -step in styles:
                    assert (styles[-step] == color) == (step <= above), (frame, part, styles)
                if step in styles:
                    assert (styles[step] == color) == (step <= below), (frame, part, styles)
        for name in frames:
            if name.startswith("empty-"):
                padding = int(args.expect != "updated" and frames[name]["rows"] > 16)
                expect_band(name, "composer", padding, padding)
        for name in ("empty-0-140x42", "empty-4-140x42", "empty-scrollback-wide"):
            expected = int(args.expect != "release" or not args.compact)
            expect_band(name, "bubble", expected, expected)
        for name in ("draft-wide", "draft-narrow"):
            expect_band(name, "composer", 1, 2)
        print("PASS", ids[0], "compact", args.compact, "frames", len(frames))
