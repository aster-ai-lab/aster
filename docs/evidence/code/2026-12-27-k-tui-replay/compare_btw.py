"""Replay the K side-question probe against the bounded TLA+ model."""
import itertools
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from candidate import select_modules, source_identity
import formal
from toolchain import EXE, ROOT, TARGET, install, sha


def observations(out):
    compiler = install()
    with tempfile.TemporaryDirectory(dir=out) as scratch:
        project = Path(scratch) / "k"
        for name in ("apps", "packages"):
            shutil.copytree(ROOT / "k" / name, project / name)
        for name in ("k.kcl", "k.lock"):
            shutil.copyfile(ROOT / "k" / name, project / name)
        shutil.copyfile(ROOT / "k/verification/btw/main.k", project / "probe.k")
        select_modules(compiler, project, TARGET, False)
        binary = Path(scratch) / ("probe" + EXE)
        subprocess.run([compiler, "build", "probe.k", "--offline", "--locked", "-o", binary],
                       check=True, cwd=project, timeout=1200)
        data = subprocess.check_output([binary], cwd=project, timeout=30)
    (out / "observed.txt").write_bytes(data)
    return data.decode("ascii").splitlines()


def compare(out, lines):
    cases = itertools.product([0, 1, 2, 31, 32], ["false", "true"], range(51))
    rows = []
    for line, (count, busy, turns) in zip(lines, cases, strict=True):
        n, flag, t, decision, result = line.split()
        if (int(n), flag, int(t)) != (count, busy, turns) or decision not in ("true", "false"):
            raise ValueError("Unexpected K probe record")
        rows.append(f"<<{n},{flag.upper()},{t},{decision.upper()},{int(result)}>>")
    module = "---- MODULE BtwProbe ----\nEXTENDS BtwSideChannelIsolation\nObserved == {"
    module += ",\n".join(rows) + r"""}
Matches == \A row \in Observed :
    LET decision == Admitted(row[1], row[3] > 0 \/ row[2], row[2], row[3])
    IN  /\ row[4] = decision
        /\ row[5] = (IF decision THEN row[3] + 1 ELSE row[3])
ASSUME Cardinality(Observed) = 510 /\ Matches
====
"""
    model = ROOT / "specs/tla/BtwSideChannelIsolation.tla"
    shutil.copyfile(model, out / model.name)
    (out / "BtwProbe.tla").write_text(module, encoding="utf-8")
    (out / "BtwProbe.cfg").write_text("CONSTANTS Limit = 32 Turns = 50\nINIT Init\nNEXT MainStep\n",
                                      encoding="utf-8")
    jar = Path(os.environ["ASTER_TLA_JAR"]).resolve(strict=True)
    if sha(jar) != formal.TLC_SHA:
        raise ValueError("Unexpected TLA+ tools archive")
    command = [os.environ.get("ASTER_JAVA", "java"), f"-Djava.io.tmpdir={out}", "-Xmx512m", "-cp", jar,
               "tlc2.TLC", "-workers", "1", "-config", "BtwProbe.cfg", "BtwProbe.tla"]
    with (out / "probe.log").open("wb") as log:
        subprocess.run(command, cwd=out, stdout=log, stderr=subprocess.STDOUT, timeout=240, check=True)
    formal.tlc_counts((out / "probe.log").read_text(encoding="utf-8"))
    print(len(rows), "K admission and recording results match the bounded model")


if __name__ == "__main__":
    destination = Path(sys.argv[1]).resolve()
    destination.mkdir(parents=True)
    digest = source_identity()[1]
    compare(destination, observations(destination))
    if digest != source_identity()[1]:
        raise ValueError("K inputs changed")
    print("K input digest", digest)
