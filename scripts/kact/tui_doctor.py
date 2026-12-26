"""Offline A/B tests for standalone diagnostics, local discovery and unconfigured setup.

Compare exit, unmodified stdout/stderr bytes and the resulting profile/workspace
tree. Also report JSON field differences, including optional probes. The Rust
baseline may create documentation and logs. Keep these as differences even
when both commands return identical JSON. No diagnostic values are archived.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import tempfile

from candidate import dump
from live_cli import require
from replay import test_environment
from toolchain import EXE, sha


TERMINALS = {
    "plain": {},
    "no-color": {"NO_COLOR": "1"},
    "apple": {"TERM_PROGRAM": "Apple_Terminal"},
    "iterm": {"TERM_PROGRAM": "iTerm.app", "COLORTERM": "truecolor"},
    "vscode": {"TERM_PROGRAM": "vscode"},
    "kitty": {"TERM": "xterm-kitty"},
    "vte": {"VTE_VERSION": "6801"},
    "tmux": {"TMUX": "/nonexistent/isolated,1,0"},
    "byobu": {"STY": "synthetic", "BYOBU_BACKEND": "screen"},
    "zellij": {"ZELLIJ": "1"},
    "ssh": {"SSH_CONNECTION": "192.0.2.2 22 192.0.2.1 22"},
    "ssh-apple": {"SSH_TTY": "/dev/tty", "TERM_PROGRAM": "Apple_Terminal"},
    "wrap": {"SSH_CLIENT": "192.0.2.2 22 22", "LC_GROK_OSC52_SINK": "1"},
}
CASES = {"doctor-" + name: (["doctor", "--json"], env, 0) for name, env in TERMINALS.items()}
CASES.update({
    "doctor-text": (["doctor"], {}, 0),
    "doctor-no-color-text": (["doctor"], TERMINALS["no-color"], 0),
    "doctor-bad-action": (["doctor", "nope"], {}, 2),
    "inspect-json": (["inspect", "--json"], {}, 0),
    "inspect-instructions": (["inspect", "--json"], {}, 0),
    "inspect-text": (["inspect"], {}, 0),
    "setup-json": (["setup", "--json"], {}, 0),
    "setup-text": (["setup"], {}, 1),
})
for command in ("doctor", "inspect", "setup"):
    CASES[command + "-help"] = ([command, "--help"], {}, 0)
    CASES[command + "-unknown"] = ([command, "--bogus"], {}, 2)
    CASES[command + "-duplicate"] = ([command, "--json", "--json"], {}, 2)

INSTALL_FILES = ("managed_config.toml", "requirements.toml", "managed_config_cache.json",
                 "managed_config.sig.json", "managed_identity.sig.json")


def digest(data):
    return hashlib.sha256(data).hexdigest()


def environment(root):
    env = test_environment(root, 1)
    env.update(TERM="xterm-256color", GROK_HOME=str(root / ".aster"),
               ASTER_DISABLE_CODEX_ACCOUNT="1", GROK_MANAGED_CONFIG="0")
    if os.name != "nt":
        env["PATH"] = "/usr/bin:/bin"
    return env


def identify(client):
    # Use the same isolated environment even for the early build-id queries.
    agent = client.with_name("aster-acp" + EXE)
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder).resolve()
        env = environment(root)
        ids = [subprocess.run([binary, "--build-id"], cwd=root, env=env, stdin=subprocess.DEVNULL,
                              capture_output=True, timeout=30, check=True).stdout.strip()
               for binary in (client, agent)]
    require(ids[0] == ids[1] and ids[0].startswith(b"aster-cli-pair-v1:"), "pair mismatch")
    return dict(build_id=ids[0].decode("ascii"), client_sha256=sha(client), acp_sha256=sha(agent))


def snapshot(root):
    records = {}
    for path in sorted(root.rglob("*")):
        value = ("link:" + str(path.readlink()) if path.is_symlink() else
                 sha(path) if path.is_file() else "directory" if path.is_dir() else "other")
        records[str(path.relative_to(root))] = value
    return records


def measure(client, root, case, marker):
    args, extra, expected = CASES[case]
    root.mkdir(mode=0o700)
    workspace = root / "工作区 with spaces"
    workspace.mkdir()
    env = environment(root) | extra
    profile = Path(env["GROK_HOME"])
    profile.mkdir()
    config = Path(env["ASTER_CONFIG"])
    config.write_bytes(config.read_bytes().replace(b'"test"', b'"' + marker + b'"'))
    if case == "inspect-instructions":
        (workspace / "AGENTS.md").write_text("Project instructions 测试\n", encoding="utf-8")
    before = snapshot(root)
    run = subprocess.run([client, *args], cwd=workspace, env=env, stdin=subprocess.DEVNULL,
                         capture_output=True, timeout=30)
    after = snapshot(root)
    data = None
    faults = []
    if run.returncode != expected:
        faults.append("exit")
    if marker in run.stdout or marker in run.stderr:
        faults.append("credential-echo")
    if args[0] == "setup" and any((profile / name).exists() for name in INSTALL_FILES):
        faults.append("managed-install")
    if any(after.get(p) != value for p, value in before.items()):
        faults.append("input-write")
    if expected == 0 and "--json" in args:
        try:
            data = json.loads(run.stdout)
        except (ValueError, UnicodeError):
            faults.append("invalid-json")
        if not isinstance(data, dict):
            faults.append("not-object")
        elif args[0] == "setup" and data.get("configured") is not False:
            faults.append("configured")
        elif args[0] == "inspect" and data.get("cwd") != str(workspace):
            faults.append("cwd")
        elif args[0] == "doctor" and not isinstance(data.get("facts"), dict):
            faults.append("missing-facts")
    row = dict(exit=run.returncode, stdout=digest(run.stdout), stderr=digest(run.stderr),
               profile_tree=digest(json.dumps(after, sort_keys=True).encode()),
               entries_added=len(after.keys() - before.keys()), faults=faults)
    return row, data


def different_fields(a, b, prefix="$"):
    if type(a) is not type(b):
        return [prefix]
    if isinstance(a, dict):
        result = []
        for key in sorted(a.keys() | b.keys()):
            path = prefix + "." + key
            if key not in a or key not in b:
                result.append(path)
            else:
                result.extend(different_fields(a[key], b[key], path))
        return result
    if isinstance(a, list):
        result = [prefix + ".length"] if len(a) != len(b) else []
        for index, (x, y) in enumerate(zip(a, b)):
            result.extend(different_fields(x, y, f"{prefix}[{index}]"))
        return result
    return [] if a == b else [prefix]


def compare(clients, case):
    rows, data = {}, {}
    marker = secrets.token_hex(24).encode()
    with tempfile.TemporaryDirectory(prefix="aster diagnostics ") as directory:
        root = Path(directory).resolve() / "profile"
        for arm, client in clients.items():
            try:
                rows[arm], data[arm] = measure(client, root, case, marker)
            except (OSError, subprocess.TimeoutExpired) as exc:
                rows[arm], data[arm] = dict(faults=[type(exc).__name__]), None
            finally:
                if root.exists():
                    shutil.rmtree(root)
    differences = [key for key in ("exit", "stdout", "stderr", "profile_tree")
                   if rows["A"].get(key) != rows["B"].get(key)]
    for arm, row in rows.items():
        if row["faults"]:
            differences.append(arm + "-contract")
    fields = different_fields(data["A"], data["B"])
    if any(marker.decode() in key for key in fields):
        fields = ["<redacted>"]
    return dict(case=case, **rows, differences=differences, json_fields=fields, equal=not differences)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("baseline", "candidate", "out"):
        parser.add_argument("--" + name, type=Path, required=True)
    args = parser.parse_args()
    clients = {arm: (folder / ("aster" + EXE)).resolve(strict=True)
               for arm, folder in (("A", args.baseline), ("B", args.candidate))}
    inputs = {arm: identify(client) for arm, client in clients.items()}
    args.out.mkdir(parents=True, mode=0o700)
    dump(args.out / "manifest.json", dict(schema="aster.k.tui-doctor.v1", arms=inputs,
         cases=CASES, script=sha(Path(__file__)), comparison=__doc__, release_eligible=False))
    failed, faults, output_mismatches, tree_mismatches = [], [], [], []
    with (args.out / "trials.jsonl").open("x", encoding="utf-8", newline="\n") as trials:
        for case in CASES:
            row = compare(clients, case)
            if not row["equal"]:
                failed.append(case)
            if "profile_tree" in row["differences"]:
                tree_mismatches.append(case)
            if set(row["differences"]).intersection({"exit", "stdout", "stderr"}):
                output_mismatches.append(case)
            if any(row[arm]["faults"] for arm in clients):
                faults.append(case)
            print(case, row["differences"] or "ok", row["json_fields"], flush=True)
            trials.write(json.dumps(row, ensure_ascii=False) + "\n")
            trials.flush()
    require(inputs == {arm: identify(client) for arm, client in clients.items()}, "CLI pair changed during test")
    dump(args.out / "report.json", dict(manifest=sha(args.out / "manifest.json"),
         trials=sha(args.out / "trials.jsonl"), total=len(CASES), passed=len(CASES) - len(failed), failed=failed,
         contract_faults=faults, output_mismatches=output_mismatches, tree_mismatches=tree_mismatches,
         same_pair=inputs["A"] == inputs["B"], release_eligible=False))
    if failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
