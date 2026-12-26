"""Compare offline model catalogs and authentication banners with isolated ACLs."""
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


def exercise(binary, case, flags, variables):
    with tempfile.TemporaryDirectory(prefix="Aster 模型 ") as tmp:
        home = Path(tmp).resolve()
        work = home / "Project 目录"
        work.mkdir()
        env = replay.test_environment(home, 0)
        env.update(variables)
        env.update(ASTER_DISABLE_CODEX_ACCOUNT="1", ASTER_DISABLE_QUARK_ACCOUNT="1", NO_COLOR="1")
        cfg = Path(env["ASTER_CONFIG"])
        if case == "empty":
            cfg.write_text("", encoding="utf-8")
        elif case == "multiple":
            data = cfg.read_text("utf-8").replace('models "gpt"', 'models "demo" { }\n  models "gpt"')
            cfg.write_text(data, encoding="utf-8")
        proc = subprocess.run([binary, "models", *flags], cwd=work, env=env, timeout=30,
                              stdin=subprocess.DEVNULL, capture_output=True)
        for stream in (proc.stdout, proc.stderr):
            require(b"synthetic-test-value" not in stream, "secret appeared in model list")
        require(not list(work.glob(".aster/sessions/*/*/session.json")) and
                not list(home.glob(".aster/sessions/*/*/summary.json")), "catalog started a conversation")
        return dict(status=proc.returncode, stdout=hashlib.sha256(proc.stdout).hexdigest(),
                    stderr=hashlib.sha256(proc.stderr).hexdigest())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("baseline", "candidate", "out"):
        parser.add_argument("--" + key, type=Path, required=True)
    args = parser.parse_args()
    clients = {arm: (folder / ("aster" + EXE)).resolve(strict=True)
               for arm, folder in (("A", args.baseline), ("B", args.candidate))}
    inputs = {key: identity(client) for key, client in clients.items()}
    args.out.mkdir(mode=0o700, parents=True)
    dump(args.out / "manifest.json", dict(schema="aster.k.tui-models.v1", arms=inputs,
         script=sha(Path(__file__)), fixture=sha(Path(replay.__file__)), release_eligible=False))
    cases = [("default", [], {}), ("empty", [], {}), ("multiple", [], {}),
             ("unexpected", ["unknown"], {}), ("empty-key", [], {"ASTER_API_KEY": ""})]
    for variable in ("ASTER_API_KEY", "GROK_CODE_ASTER_API_KEY", "GROK_DEPLOYMENT_KEY"):
        cases.append((variable, [], {variable: "synthetic-test-value"}))
    passed = 0
    with (args.out / "trials.jsonl").open("x", encoding="utf-8", newline="\n") as log:
        for case, flags, variables in cases:
            arms = {arm: exercise(exe, case, flags, variables) for arm, exe in clients.items()}
            require(arms["A"]["status"] == (2 if flags else 0), "reference failed")
            diff = [field for field in arms["A"] if arms["A"][field] != arms["B"][field]]
            passed += not diff
            log.write(json.dumps(dict(case=case, differences=diff, **arms)) + "\n")
            print(case, diff)
    require(inputs == {key: identity(client) for key, client in clients.items()}, "pair changed")
    dump(args.out / "report.json", dict(total=len(cases), passed=passed, release_eligible=False,
         trials=sha(args.out / "trials.jsonl"), manifest=sha(args.out / "manifest.json")))
    if passed != len(cases):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
