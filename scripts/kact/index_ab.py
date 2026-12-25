"""Verify Aster Vec FTS v1 disk interchange, including refusal on tampering."""
import argparse
import json
import os
import shutil
import subprocess
import tempfile
import time
from pathlib import Path

from candidate import dump
from contracts import reference, rust_options
from paired_run import Wire, finish
from toolchain import ROOT, EXE, install, sha

CONFIG = '''default_model = "fixture/unavailable"
providers "fixture" {
  api_key = "offline"
  base_url = "http://127.0.0.1:9/v1"
  models "unavailable" {}
}
'''
FILES = {"core.rs": 'fn RustABCToken_count34() { println!("hello"); }\n',
         "sample.md": "# 检索示例\nA stable publication.\n", "units.txt": "The new zephyr module.\n"}


def adapters(out, anchor):
    opts = rust_options(anchor or reference())
    opts.remove("--test")
    targets = [out / (letter + EXE) for letter in ("A", "B")]
    subprocess.run([*opts, ROOT / "k/verification/index/reference.rs", "-o", targets[0]], check=True, cwd=ROOT)
    compiler = install()
    subprocess.run([compiler, "lock", "--locked", "--offline"], cwd=ROOT / "k", check=True)
    subprocess.run([compiler, "build", "verification/index/main.k", "--offline", "-o", targets[1]],
                   cwd=ROOT / "k", check=True)
    return targets


def publish_reference(root, ws, binary):
    home, state = root / "home", root / "state"
    state.mkdir()
    (home / ".aster").mkdir(parents=True)
    (home / ".aster/config.acl").write_text(CONFIG)
    env = dict(PATH=os.environ["PATH"], HOME=str(home), USERPROFILE=str(home), ASTER_STATE_HOME=str(state),
               ASTER_DISABLE_CODEX_ACCOUNT="1", ASTER_DISABLE_CURSOR_ACCOUNT="1", ASTER_DISABLE_GROK_ACCOUNT="1")
    proc = subprocess.Popen([binary, "--cwd", "."], env=env, cwd=ws, stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, start_new_session=True)
    row = {}
    try:
        wire = Wire(proc, row, 30)
        for n, (method, params) in enumerate((
                ("initialize", dict(protocolVersion=1, clientCapabilities={})),
                ("session/new", dict(cwd=str(ws.resolve()), mcpServers=[]))), 1):
            wire.send(dict(id=n, method=method, params=params))
            while True:
                _, raw = wire.inbox.get(timeout=30)
                msg = json.loads(raw)
                if msg.get('id') == n:
                    if "result" not in msg:
                        raise ValueError("reference RPC failed")
                    break
        stop = time.monotonic() + 30
        while not (ws / ".aster/index/CURRENT").is_file():
            if time.monotonic() > stop:
                raise TimeoutError("no automatic publication")
            time.sleep(.02)
    finally:
        finish(proc, row, 10)
    return row["exit"] == 0


def run(directory, acp, rust, k):
    checks = {}
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp).resolve()
        for arm in ("A", "B"):
            ws = root / arm
            ws.mkdir()
            for name, text in FILES.items():
                (ws / name).write_text(text, encoding="utf-8")
            (ws / ".env").write_text("private_content=offline")
            if arm == 'A':
                checks['rust_published'] = publish_reference(root, ws, acp)
            else:
                checks['k_published'] = subprocess.run([k, ws], timeout=40).returncode == 0
            base = ws / ".aster/index"
            current = base / "CURRENT"
            gen = base / current.read_text().strip()
            index = json.loads((gen / "manifest.json").read_bytes())
            checks[f'{arm}_admission'] = (sorted(item["path"] for item in index["chunks"]) == sorted(FILES))
            dump(directory / f"{arm}.manifest.json", index)
            result = subprocess.check_output([rust, ws, "rustABCToken_count34", "检索", "zephyr", "private_content"],
                                             timeout=30)
            rows = [json.loads(line) for line in result.splitlines()]
            dump(directory / f"{arm}.rust-search.json", rows)
            checks[f'{arm}_rust_read'] = [r[0]['path'] if r else None for r in rows] == [*FILES, None]

            def check():
                return subprocess.run([k, ws, 'read-only'], timeout=30, capture_output=True).returncode

            checks[f'{arm}_k_read'] = check() == 0
            for name, asset in (("source", ws / "core.rs"), ("manifest", gen / "manifest.json"),
                                ("collection", gen / "collection/manifest.json"),
                                ("payload", next((gen / "collection/segments").glob("*.bin"))),
                                ("pointer", current)):
                saved = asset.read_bytes()
                asset.write_bytes(saved[:-1] + bytes([saved[-1] ^ 7]) if name != "pointer" else b"../foreign\n")
                checks[f'{arm}_refused_{name}'] = check() == 3
                asset.write_bytes(saved)
            checks[f'{arm}_recovered'] = check() == 0
    report = dict(schema="aster.k.snapshot-interchange.v1", acp=sha(acp), reference=sha(rust),
                  candidate=sha(k), checks=checks, passed=all(checks.values()))
    dump(directory / "report.json", report)
    print(json.dumps(report, indent=2))
    if not report["passed"]:
        raise SystemExit(1)


if __name__ == '__main__':
    p = argparse.ArgumentParser()
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--acp", type=Path, required=True)
    p.add_argument("--anchor", type=Path)
    p.add_argument("--executables", nargs=2, type=Path)
    args = p.parse_args()
    dest = args.out.resolve()
    dest.mkdir(parents=True)
    run(dest, args.acp.resolve(), *(args.executables or adapters(dest, args.anchor)))
