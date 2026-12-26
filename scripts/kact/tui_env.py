"""Compare aster env in independent temporary homes using synthetic values.

Only the temporary root differs in command output. Save normalized stream
digests and hashes of the actual declaration bytes after every operation.
No environment data or tool executables are inherited from either ACL.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import stat
import tempfile

from candidate import dump
from live_cli import identity, require
import replay
from toolchain import EXE, sha
from tui_sessions import invoke


def snapshot(path):
    if not path.is_file():
        return None
    return dict(contents=sha(path), mode=stat.S_IMODE(path.stat().st_mode),
                link=os.readlink(path) if path.is_symlink() else None)


def measure(client):
    with tempfile.TemporaryDirectory(prefix="Aster env 目录 ") as tmp:
        root = Path(tmp).resolve()
        require(not any((p / ".aster/env.acl").exists() for p in root.parents),
                "temporary directory has inherited env.acl declarations")
        home = root / "global home"
        parent = root / "parent"
        cwd = parent / "working 中文"
        cwd.mkdir(parents=True)
        user = home / "env.acl"
        ancestor = parent / ".aster" / "env.acl"
        local = cwd / ".aster" / "env.acl"
        env = replay.test_environment(root, 1)
        env["ASTER_HOME"] = str(home)
        rows = {}

        def step(case, *args, status=0):
            run = invoke(client, ["env", *args], cwd, env)
            streams = {part: hashlib.sha256(run[part].replace(str(root), "<root>").encode()).hexdigest()
                       for part in ("stdout", "stderr")}
            rows[case] = dict(status=run["status"], expected=status, **streams, project=snapshot(local),
                              ancestor=snapshot(ancestor), user=snapshot(user), tools=(home / "tools").is_dir())
            return run

        step("empty", "show")
        step("empty-json", "show", "--json")
        step("unset-before-create", "unset", "TEST_A", status=1)
        step("set-global", "set", "--global", "TEST_A=outer", "--json")
        step("set-local", "set", "TEST_A=inner=5")
        step("set-empty", "set", "EMPTY=")
        step("set-escaped", "set", 'SPECIAL=中"文\r\n\\path\t', "--json")
        step("show-values", "show")
        step("show-values-json", "show", "--json")
        step("replace", "set", "--json", "TEST_A=new")
        step("unset-json", "unset", "TEST_A", "--json")
        step("fallback", "show")
        step("unset-absent", "unset", "TEST_A", status=1)
        step("unset-last-global", "unset", "--global", "TEST_A")
        step("no-assignment", "set", "TEST_A", status=1)
        step("empty-name", "set", "=bad", status=1)
        step("invalid-name", "set", "9INVALID=value", status=1)
        step("missing-argument", "set", status=2)
        step("missing-unset", "unset", status=2)
        step("invalid-option", "show", "--global", status=2)
        step("duplicate-option", "show", "--json", "--json", status=2)
        step("unknown-command", "unknown", status=2)
        for file in (ancestor, local, user):
            file.parent.mkdir(parents=True, exist_ok=True)
        user.write_text('env { tools { tool "uv" {} tool "node" { version = "18" } } '
                        'vars { var "X" { value = "global" } } }', encoding="utf-8")
        ancestor.write_text('env { tools { tool "node" { version = ["22", "20"] } } '
                            'vars { var "X" { value = "ancestor" } } }', encoding="utf-8")
        local.write_text('# comment\nenv { tools { tool "my-tool" { version = "prefix:3" } } '
                         'vars { var "Y" { value = "near" } } }', encoding="utf-8")
        if os.name == "posix":
            local.chmod(0o640)
        step("merged", "show")
        result = step("merged-json", "show", "--json")
        if result["status"] == 0:
            parsed = json.loads(result["stdout"])
            rows["merged-json"]["semantic_match"] = (
                parsed["vars"] == {"X": "ancestor", "Y": "near"}
                and parsed["tools"] == {"uv": "latest", "my-tool": "prefix:3", "node": ["22", "20"]})
        step("edit-retains-tools", "set", "X=nearest")
        step("nearest", "show", "--json")
        step("unset-retains-tools", "unset", "X")
        if os.name == "posix":
            target = local.with_name("actual.acl")
            local.rename(target)
            local.symlink_to(target.name)
            step("file-link", "set", "VIA=link")
            rows["file-link"]["target"] = snapshot(target)
            local.unlink()
        for name, text in (
            ("duplicate-var", 'env { vars { var "X" {value="a"} var "X" {value="b"} } }'),
            ("invalid-tool-name", 'env { tools { tool "bad!" {} } }'),
            ("missing-value", 'env { vars { var "X" {} } }'),
            ("expression", 'env { vars { var "X" { value = env("HOME") } } }'),
            ("invalid-type", 'env { vars { var "X" { value = 33 } } }'),
            ("array-empty", 'env { tools { tool "node" {version=[]} } }'),
            ("unknown", 'env { unsupported {} }'),
            ("oversize", "#" * (1024 * 1024 + 1)),
        ):
            local.write_text(text, encoding="utf-8")
            before = snapshot(local)
            step(name, "set", "NEW=value", status=1)
            require(snapshot(local) == before, "invalid declaration was overwritten")
        return rows


def check(clients, log):
    a, b = (measure(clients[key]) for key in ("A", "B"))
    require(a.keys() == b.keys(), "incomplete comparison")
    failed = []
    for case, left in a.items():
        right = b[case]
        require(left["expected"] == left["status"] and left.get("semantic_match", True),
                f"baseline contract failed for {case}")
        differences = [k for k in sorted(left.keys() | right.keys()) if left.get(k) != right.get(k)]
        if differences:
            failed.append(case)
        print(case, differences or "ok", flush=True)
        log.write(json.dumps(dict(case=case, A=left, B=right, differences=differences)) + "\n")
    return len(a), failed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("baseline", "candidate", "out"):
        parser.add_argument("--" + key, type=Path, required=True)
    args = parser.parse_args()
    clients = {arm: (folder / ("aster" + EXE)).resolve(strict=True)
               for arm, folder in (("A", args.baseline), ("B", args.candidate))}
    inputs = {key: identity(client) for key, client in clients.items()}
    args.out.mkdir(mode=0o700, parents=True)
    dump(args.out / "manifest.json", dict(schema="aster.k.tui-env.v1", arms=inputs,
         script=sha(Path(__file__)), fixture=sha(Path(replay.__file__)), comparison=__doc__, release_eligible=False))
    with (args.out / "trials.jsonl").open("x", encoding="utf-8", newline="\n") as log:
        total, failed = check(clients, log)
    require(inputs == {key: identity(client) for key, client in clients.items()}, "CLI pair changed")
    dump(args.out / "report.json", dict(manifest=sha(args.out / "manifest.json"),
         trials=sha(args.out / "trials.jsonl"), total=total, passed=total-len(failed),
         failed=failed, same_pair=inputs["A"] == inputs["B"], release_eligible=False))
    if failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
