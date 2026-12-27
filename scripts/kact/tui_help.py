"""Exercise --help at every command path from a frozen clap inventory."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile

from candidate import dump
from live_cli import identity, require
import replay
from toolchain import EXE, sha


def paths(node, prefix=()):
    yield prefix
    for child in node["children"]:
        for name in (child["name"], *child["aliases"]):
            yield from paths(child, (*prefix, name))


def observe(binary, command):
    with tempfile.TemporaryDirectory(prefix="Aster 帮助 ") as temp:
        root = Path(temp).resolve()
        env = replay.test_environment(root, 0)
        env.update(NO_COLOR="1", COLUMNS="100", TERM="dumb")
        proc = subprocess.run([binary, *command, "--help"], cwd=root, env=env, timeout=30,
                              capture_output=True, stdin=subprocess.DEVNULL)
        return dict(status=proc.returncode, stdout_bytes=len(proc.stdout),
                    stdout=hashlib.sha256(proc.stdout).hexdigest(), stderr=hashlib.sha256(proc.stderr).hexdigest())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("registry", "baseline", "candidate", "out"):
        parser.add_argument("--" + key, type=Path, required=True)
    args = parser.parse_args()
    registry = json.loads(args.registry.read_bytes())
    clients = {arm: (folder / ("aster" + EXE)).resolve(strict=True)
               for arm, folder in (("A", args.baseline), ("B", args.candidate))}
    inputs = {key: identity(client) for key, client in clients.items()}
    require(inputs["A"]["build_id"] == registry["build_id"] and
            inputs["A"]["client_sha256"] == registry["executables"]["aster" + EXE] and
            inputs["A"]["acp_sha256"] == registry["executables"]["aster-acp" + EXE],
            "The prior inventory does not describe this reference")
    commands = list(paths(registry["cli"]))
    require(len(commands) == len(set(commands)), "duplicate command path")
    args.out.mkdir(mode=0o700, parents=True)
    dump(args.out / "manifest.json", dict(schema="aster.k.tui-help.v1", registry=sha(args.registry),
         arms=inputs, script=sha(Path(__file__)), fixture=sha(Path(replay.__file__)), release_eligible=False))
    matched = accepted = 0
    with (args.out / "trials.jsonl").open("x", encoding="utf-8", newline="\n") as log:
        for command in commands:
            arms = {key: observe(client, command) for key, client in clients.items()}
            require(arms["A"]["status"] == 0 and arms["A"]["stdout_bytes"], f"missing help for {command}")
            diff = [field for field in arms["A"] if arms["A"][field] != arms["B"][field]]
            matched += not diff
            accepted += arms["B"]["status"] == 0
            log.write(json.dumps(dict(command=command, differences=diff, **arms)) + "\n")
            log.flush()
    require(inputs == {key: identity(client) for key, client in clients.items()}, "CLI pair changed during test")
    dump(args.out / "report.json", dict(manifest=sha(args.out / "manifest.json"),
         trials=sha(args.out / "trials.jsonl"), total=len(commands), passed=matched,
         candidate_exit_zero=accepted, release_eligible=False))
    print(matched, "exact matches from", len(commands), "paths")
    if matched != len(commands):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
