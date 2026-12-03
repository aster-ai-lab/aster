"""Drive fullscreen and Minimal chrome through a disposable loopback model and native PTY."""

import argparse
import contextlib
import errno
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import pty
import select
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time

sys.dont_write_bytecode = True
replay_path = Path(__file__).resolve().parent.parent / '2026-12-02-tui-recovery-acceptance' / 'replay.py'
spec = importlib.util.spec_from_file_location('replay', replay_path)
replay = importlib.util.module_from_spec(spec)
spec.loader.exec_module(replay)

MODEL = 'team-reasoning-multilingual-review-release-coverage-large-instruct'
SIZES = [(140, 40), (96, 28), (68, 18)]

class ChromeFixture(replay.Fixture):
    def __init__(self, directory, pair):
        super().__init__(directory, pair / 'aster', pair / 'aster-acp', 'chrome')
        config = self.config.read_text(encoding='utf-8')
        config = config.replace('mock/gpt', f'mock/{MODEL}').replace(
            'models "gpt" { }', f'models "{MODEL}" {{\n'
            '  contextTokens = 100000\n'
            '  modalities = { input = ["text"], output = ["text"] }\n'
            '}')
        self.config.write_text(config, encoding='utf-8')
        for command in (
            ['git', 'init', '-q', '-b', 'chrome-main'],
            ['git', 'add', 'source.txt'],
            ['git', '-c', 'user.name=fixture', '-c', 'user.email=fixture@example.invalid',
                'commit', '-qm', 'fixture'],
        ):
            subprocess.run(command, cwd=self.workspace, check=True, env=self.env)

    def handler(self):
        class Model(super().handler()):
            def do_GET(self):
                self.send_body('application/json', json.dumps({'data': [
                    {'id': MODEL, 'context_window': 100_000}
                ]}))
            def respond(self, payload, reply):
                if not isinstance(reply, str) or not reply.startswith('CHROME-COMPLETE'):
                    return super().respond(payload, reply)
                usage = {'prompt_tokens': 84_000, 'completion_tokens': 20, 'total_tokens': 84_020}
                chunks = [
                    {'choices': [{'index': 0, 'delta': {'role': 'assistant', 'content': reply}}]},
                    {'choices': [{'index': 0, 'delta': {}, 'finish_reason': 'stop'}], 'usage': usage},
                ]
                self.send_body('text/event-stream', ''.join(
                    'data: ' + json.dumps(chunk) + '\n\n' for chunk in chunks
                ) + 'data: [DONE]\n\n')
        return Model

    def reply(self, payload):
        ordinary = super().reply(payload)
        if ordinary == 'Fixture reply.':
            self.holding.set()
            if not self.finished.wait(20):
                raise AssertionError('driver did not release the held turn')
            return 'CHROME-COMPLETE 中文 English'
        return ordinary

class Tui:
    def __init__(self, fixture, decoder, mode, output):
        self.output = output
        self.cols, self.rows = SIZES[0]
        env = {**fixture.env, 'TERM':'xterm-256color', 'TERM_PROGRAM':'Apple_Terminal',
               'COLORTERM':'truecolor'}
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            self.apply_size()
            os.chdir(fixture.workspace)
            os.execve(fixture.cli, ['aster', '--' + mode, '--model', f'mock/{MODEL}'], env)
        self.reader = subprocess.Popen([str(decoder)], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.source = output.with_suffix('.ansi').open('wb')
        self.cpr_tail = b''
        self.vt(f'resize {self.rows} {self.cols}\n')

    def __enter__(self):
        return self

    def __exit__(self, *_):
        with contextlib.suppress(ProcessLookupError, PermissionError):
            os.killpg(self.pid, signal.SIGTERM)
        os.close(self.fd)
        os.waitpid(self.pid, 0)
        self.reader.stdin.close()
        self.reader.wait(timeout=5)
        self.reader.stdout.close()
        self.source.close()

    def vt(self, command, data=b''):
        self.reader.stdin.write(command.encode() + data)
        self.reader.stdin.flush()

    def apply_size(self):
        fcntl.ioctl(0 if self.pid == 0 else self.fd, termios.TIOCSWINSZ,
                    struct.pack('HHHH', self.rows, self.cols, 0, 0))

    def keys(self, data):
        os.write(self.fd, data)

    def submit(self, text):
        self.keys(b'\x1b[200~' + text.encode() + b'\x1b[201~\r')

    def resize(self, cols, rows):
        self.cols, self.rows = cols, rows
        self.vt(f'resize {rows} {cols}\n')
        self.apply_size()
        return self.pump(.65)

    def pump(self, wait=.2):
        deadline = time.monotonic() + wait
        while (remaining := deadline - time.monotonic()) > 0:
            if not select.select([self.fd], [], [], remaining)[0]:
                break
            try:
                data = os.read(self.fd, 65536)
            except OSError as error:
                if error.errno != errno.EIO:
                    raise
                data = b''
            if not data:
                raise RuntimeError('PTY exited')
            self.source.write(data)
            self.vt(f'data {len(data)}\n', data)
            cpr = self.cpr_tail + data
            if b'\x1b[6n' in cpr:
                self.keys(f'\x1b[{min(12, self.rows)};1R'.encode())
            self.cpr_tail = cpr[-3:]
        self.vt('screen\n')
        cursor = self.reader.stdout.readline().decode()
        screen = ''.join(self.reader.stdout.readline().decode() for _ in range(self.rows))
        return f'{self.cols}x{self.rows} cursor {cursor}{screen}'

    def save(self, name, screen):
        self.output.with_name(self.output.name + '-' + name + '.txt').write_text(screen, encoding='utf-8')

    def wait(self, label, predicate, seconds=15):
        trusted = False
        until = time.monotonic() + seconds
        while time.monotonic() < until:
            screen = self.pump()
            if not trusted and 'Do you trust the contents' in screen:
                self.keys(b'y')
                trusted = True
            if predicate(screen):
                result = self.pump(.4)
                self.save(label, result)
                return result
        self.save(label + '-timeout', screen)
        raise AssertionError(f'{label}\n{screen}')

def run(args, mode):
    frames = {}
    with tempfile.TemporaryDirectory(prefix='aster-chrome-fixture-') as directory:
        with ChromeFixture(Path(directory), args.pair) as fixture:
            build_ids = [
                subprocess.check_output([binary, '--build-id'], env=fixture.env,
                                        text=True, timeout=10).strip()
                for binary in (fixture.cli, fixture.acp)
            ]
            assert build_ids[0] == build_ids[1], build_ids
            print(mode, build_ids[0], flush=True)
            with Tui(fixture, args.vt, mode, args.output / mode) as tui:
                tui.wait('startup', lambda screen: 'Type a message' in screen or '/help' in screen)
                tui.submit('CHROME_FIXTURE 中文')
                tui.wait('running', lambda _: fixture.holding.is_set())
                for cols, rows in SIZES:
                    frames['running', cols] = tui.resize(cols, rows)
                    tui.save(f'running-{cols}x{rows}', frames['running', cols])
                fixture.finished.set()
                tui.wait('idle', lambda screen: 'CHROME-COMPLETE' in screen)
                for cols, rows in SIZES:
                    frames['idle', cols] = tui.resize(cols, rows)
                    tui.save(f'idle-{cols}x{rows}', frames['idle', cols])
                if mode == 'fullscreen':
                    verify_context_hover(tui)
                    if args.compact_mode:
                        tui.resize(*SIZES[-1])
                        verify_compact_mode(tui, fixture)
            assert not fixture.handlers, fixture.handlers
    return frames


def verify_context_hover(tui):
    normal = tui.resize(*SIZES[0])
    row_number, header = next(
        (row, line) for row, line in enumerate(normal.splitlines()[1:], 1)
        if '● chrome-main' in line
    )
    column = header.index('84K/100K') + 1
    tui.keys(f'\x1b[<35;{column};{row_number}M'.encode())
    hovered = tui.wait('context-hover', lambda frame: '84.0% /compact' in frame)
    hover_header = hovered.splitlines()[row_number]
    assert hover_header.index('84K/100K') == header.index('84K/100K'), hovered
    assert hover_header.index('/compact') == header.index('/compact'), hovered
    print('fullscreen context hover changed precision without moving adjacent cells', flush=True)
    tui.keys(b'\x1b[<35;1;1M')


def verify_compact_mode(tui, fixture):
    config = Path(fixture.env['ASTER_HOME']) / 'config.toml'

    def value_is(value):
        return config.exists() and f'compact_mode = {value}' in config.read_text(encoding='utf-8')

    assert not value_is('true'), 'short-screen auto-compact persisted the user value'
    tui.submit('/compact-mode')
    tui.wait('compact-on-short', lambda _: value_is('true'))
    tui.save('compact-on-wide', tui.resize(*SIZES[0]))
    assert value_is('true'), 'growing past the threshold changed the user setting'
    tui.resize(*SIZES[-1])
    tui.submit('/compact-mode')
    tui.wait('compact-off-short', lambda _: value_is('false'))
    tui.save('compact-off-wide', tui.resize(*SIZES[0]))
    assert value_is('false'), 'short-screen auto-compact overwrote explicit off'
    print('fullscreen compact preference persisted explicit on/off through narrow/wide resize', flush=True)


def check(mode, frames):
    failures = []
    for (state, width), frame in frames.items():
        label = f'{mode} {state} {width} columns'
        should_show = (
            '● chrome-main',
            ':shortcuts',
            'mock/team-reasoning',
            'CHROME-COMPLETE 中文 English' if state == 'idle' else 'turn ',
        ) if mode == 'fullscreen' else (
            'ctrl+o transcript',
            'mock/team-reasoning',
            '84K / 100K (84%) /compact' if state == 'idle' else '— / 100K',
            'CHROME-COMPLETE 中文 English' if state == 'idle' else 'turn ',
        )
        for text in should_show:
            if text not in frame:
                failures.append(f'{label} missing {text!r}')
        if mode != 'fullscreen':
            continue
        context = '84K/100K (84%) /compact' if width >= 100 else '84K / 100K'
        if state == 'idle' and context not in frame:
            failures.append(f'{label} missing header context {context!r}')
        expected = 'Σ 84k tokens' if state == 'idle' else 'Σ 0 tokens'
        if frame.count(expected) != 1 or '— tok/s' in frame:
            failures.append(f'{label} must paint {expected!r} once without placeholder throughput')
        if width >= 80 and 'Ctrl+p:commands' not in frame:
            failures.append(f'{label} missing the commands hint')
        if state == 'running' and 'Ctrl+c:cancel' not in frame:
            failures.append(f'{label} missing the active cancel hint')
    return failures

if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('pair', type=Path)
    parser.add_argument('vt', type=Path)
    parser.add_argument('output', type=Path)
    parser.add_argument('--mode', choices=('both', 'fullscreen', 'minimal'), default='both')
    parser.add_argument('--verify', action='store_true')
    parser.add_argument('--compact-mode', action='store_true')
    args = parser.parse_args()
    args.pair = args.pair.resolve()
    args.vt = args.vt.resolve()
    args.output.mkdir(parents=True, exist_ok=True)
    failures = []
    for mode in (('fullscreen', 'minimal') if args.mode == 'both' else (args.mode,)):
        frames = run(args, mode)
        if args.verify:
            failures.extend(check(mode, frames))
    for failure in failures:
        print(f'FAIL {failure}')
    if failures:
        sys.exit(1)
    if args.verify:
        print('PASS chrome assertions for all selected states and widths')
