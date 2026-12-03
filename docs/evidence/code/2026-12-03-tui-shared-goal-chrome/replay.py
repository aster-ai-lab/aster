"""Check common durable Goal chrome through native PTY and loopback ACP."""
import argparse
import importlib.util
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import threading
import unicodedata

sys.dont_write_bytecode = True
WIDE = (140, 42)
NARROW = (68, 18)
EXPLICIT_NARROW = (68, 24)
MODES = {'fullscreen': 'fullscreen', 'inline': 'no-alt-screen', 'minimal': 'minimal'}


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


REPO = next(parent for parent in Path(__file__).resolve().parents
            if (parent / '.git').exists() and (parent / 'docs/evidence/code').is_dir())
EVIDENCE = REPO / 'docs/evidence/code'
chrome = load('workspace_chrome', EVIDENCE / '2026-12-03-tui-workspace-chrome/chrome_replay.py')
terminal = load('goal_terminal', EVIDENCE / '2026-12-02-tui-recovery-acceptance/terminal_replay.py')
chrome.SIZES = [WIDE, NARROW]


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


def chip(mode, collapsed):
    return '[Goal active 0/2]' if mode == 'minimal' or collapsed else '[Goal active]'


def frame_rows(frame):
    return frame.splitlines()[1:]


def terminal_columns(text):
    return sum(0 if unicodedata.combining(c) else 2 if unicodedata.east_asian_width(c) in 'FW' else 1 for c in text)


def mouse_click_chip(tui, frame, label):
    ((row, line),) = [(row, line) for row, line in enumerate(frame_rows(frame), 1) if label in line]
    column = terminal_columns(line[:line.index(label)]) + 2
    tui.vt(f'cell {row - 1} {column - 1}\n')
    probe = tui.reader.stdout.readline().decode().strip()
    assert probe.endswith('"G"'), (probe, row, column, label)
    tui.keys(f'\x1b[<0;{column};{row}M\x1b[<0;{column};{row}m'.encode())
    return {'column': column, 'row': row, 'cell': probe}


def check_live(mode, frame, collapsed=False):
    label = chip(mode, collapsed)
    rows = frame_rows(frame)
    assert frame.count(label) == 1, (mode, label, frame)
    assert 'Goal in progress.' not in frame and '目标进行中' not in frame, frame
    assert 'Completed 0 of 2 steps.' not in frame and '已完成 0/2 项。' not in frame, frame
    live_rows = [row for row in rows if 'Subagent:' in row and re.search(r'\d+(?:\.\d+)?s\b', row)]
    assert live_rows, (mode, 'running activity', frame)
    if mode == 'minimal':
        assert any(label in row for row in live_rows), (mode, 'same activity/chip row', frame)
    else:
        assert frame.count('Tasks  0/2') == (not collapsed), frame
        assert (terminal.FIRST_STEP in frame and terminal.SECOND_STEP in frame) == (not collapsed), frame
        assert 'Queue a follow-up' in frame and '[stop]' in frame, frame
    return {'chip': label, 'activity_line': live_rows[0].strip()}


def check_explicit(frame):
    rows = frame_rows(frame)
    prompt_rows = [index for index, row in enumerate(rows) if '/goal status' in row and 'Goal ' not in row]
    assert prompt_rows, frame
    body = rows[prompt_rows[-1] + 1:]
    headings = ('Goal in progress.', 'Goal not complete yet.', 'Goal waiting for a result.', 'Goal paused.')
    assert sum(row.rstrip(" █").strip() in headings for row in body) == 1, ('status heading / no special rail', frame)
    assert sum('Completed 0 of 2 steps.' in row for row in body) == 1, frame
    assert any('□ ' + terminal.FIRST_STEP in row for row in body), frame
    assert any('□ ' + terminal.SECOND_STEP in row for row in body), frame
    for row in (line for line in body if any(marker in line for marker in (*headings, 'Completed 0 of 2 steps.', terminal.FIRST_STEP, terminal.SECOND_STEP))):
        assert '┃' not in row and '│' not in row and not re.search(r'\d+\s*%', row), row
    return [row.strip() for row in body if row.strip()]


def run(pair, vt, mode, output):
    row = {'mode': mode, 'flag': '--' + MODES[mode], 'checks': {}}
    with tempfile.TemporaryDirectory(prefix=f'aster-goal-shared-{mode}-') as directory:
        with GoalFixture(Path(directory), pair) as fixture:
            with chrome.Tui(fixture, vt, MODES[mode], output / mode) as tui:
                tui.wait('startup', lambda screen: 'Type a message' in screen or '/help' in screen)
                tui.submit('/goal ' + terminal.OBJECTIVE)
                gate = tui.wait('child-start', lambda screen: 'Allow task?' in screen or fixture.server.child_started.is_set())
                if 'Allow task?' in gate and not fixture.server.child_started.is_set():
                    tui.keys(b'\r')
                wide = tui.wait('open-wide', lambda screen: fixture.server.child_started.is_set() and 'turn ' in screen
                                and ('Subagent' in screen or '[stop]' in screen))
                row['checks']['wide_active'] = check_live(mode, wide)
                assert terminal.OBJECTIVE in wide and terminal.FIRST_STEP in wide and terminal.SECOND_STEP in wide, wide
                if mode != 'minimal':
                    row['checks']['mouse_focus'] = mouse_click_chip(tui, wide, chip(mode, False))
                    focused = tui.wait('tasks-focused', lambda screen: 'h:toggle done' in screen)
                    check_live(mode, focused)
                    tui.keys(b'\x14')
                    collapsed = tui.wait('tasks-keyboard-collapsed', lambda screen: chip(mode, True) in screen)
                    row['checks']['keyboard_collapsed'] = check_live(mode, collapsed, collapsed=True)
                narrow = tui.resize(*NARROW)
                tui.save('active-narrow', narrow)
                row['checks']['narrow_active'] = check_live(mode, narrow, collapsed=(mode != 'minimal'))
                wide_again = tui.resize(*WIDE)
                tui.save('active-restored-wide', wide_again)
                row['checks']['restored_active'] = check_live(mode, wide_again, collapsed=(mode != 'minimal'))
                if mode != 'minimal':
                    row['checks']['mouse_reopens'] = mouse_click_chip(tui, wide_again, chip(mode, True))
                    reopened = tui.wait('tasks-mouse-reopened', lambda screen: 'h:toggle done' in screen and terminal.SECOND_STEP in screen)
                    check_live(mode, reopened)
                    tui.keys(b'\x14')
                    tui.wait('tasks-reclosed', lambda screen: chip(mode, True) in screen)
                fixture.server.release_child.set()
                tui.wait('goal-stopped', lambda screen: terminal.READY in screen and 'turn ' not in '\n'.join(frame_rows(screen)[-6:])
                         and ('[stop]' not in screen or mode=='minimal'), seconds=20)
                tui.submit('/goal status')
                final = tui.wait('explicit-status-wide', lambda screen: '/goal status' in screen and terminal.FIRST_STEP in screen
                                 and terminal.SECOND_STEP in screen and 'Completed 0 of 2 steps.' in screen, seconds=12)
                row['checks']['explicit_status_wide'] = check_explicit(final)
                final_narrow = tui.resize(*EXPLICIT_NARROW)
                tui.save('explicit-status-narrow', final_narrow)
                row['checks']['explicit_status_narrow'] = check_explicit(final_narrow)
        raw = (output / mode).with_suffix('.ansi').read_bytes()
        assert (b'\x1b[?1049h' in raw) == (mode == 'fullscreen'), (mode, 'alternate-screen transcript')
        row['checks']['alt_screen_escape'] = mode=='fullscreen'
        row['checks']['original_chinese_rendered'] = True
    return row


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('pair', type=Path)
    parser.add_argument('vt', type=Path)
    parser.add_argument('output', type=Path)
    parser.add_argument('--mode', action='append', choices=tuple(MODES))
    args = parser.parse_args()
    pair, vt, output = [path.resolve() for path in (args.pair, args.vt, args.output)]
    output.mkdir(parents=True, exist_ok=True)
    versions = {name: subprocess.check_output([str(pair / name), '--version'], text=True, timeout=10).strip()
                for name in ('aster','aster-acp')}
    ids = {name: subprocess.check_output([str(pair / name), '--build-id'], text=True, timeout=10).strip()
           for name in versions}
    assert len(set(ids.values())) == 1, ids
    report = {'build_id': ids['aster'], 'versions': versions, 'checks': [], 'failures': []}
    for mode in args.mode or MODES:
        try:
            report['checks'].append(run(pair, vt, mode, output))
            print('PASS', mode, ids['aster'], flush=True)
        except Exception as error:
            report['failures'].append({'mode': mode, 'type': type(error).__name__, 'error': str(error)})
            print('FAIL', mode, error, flush=True)
    (output / 'checks.json').write_text(json.dumps(report, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
    return int(bool(report['failures']))


if __name__ == '__main__':
    sys.exit(main())
