"""Check session-scoped local search retries and three independent mutations."""
import argparse
from pathlib import Path
import tempfile

import formal


def verify(out):
    out.mkdir(parents=True)
    source = Path(__file__).resolve().parents[2] / "verification/k-wiki"
    original = formal.MODEL
    traces = {}
    try:
        for skip in ("reuse", "session", "failure"):
            with tempfile.TemporaryDirectory() as tmp:
                control = Path(tmp)
                for name in ("WikiRetry.tla", "WikiRetry.cfg"):
                    data = (source / name).read_text()
                    (control / name).write_text(data.replace('Mutation = "none"', f'Mutation = "{skip}"'))
                formal.MODEL = control
                try:
                    formal.model_check(control, "WikiRetry", skip)
                except ValueError:
                    log = (control / "WikiRetry.log").read_text()
                    marker = "Error: Invariant Sound is violated."
                    if marker not in log or "<Search " not in log:
                        raise
                    trace = log[log.index(marker):].split("states generated")[0].rsplit("\n", 1)[0]
                    path = out / (skip + ".txt")
                    path.write_text(trace + "\n")
                    traces[skip] = formal.sha(path)
                else:
                    raise ValueError(f"Missed {skip} mutation")
        formal.MODEL = source
        result = formal.model_check(out, "WikiRetry",
                                    "two sessions, three distinct keys, capacity two, three lookup outcomes")
    finally:
        formal.MODEL = original
    result.update(counterexamples=traces, runner=formal.sha(Path(__file__)), release_eligible=False)
    formal.dump(out / "report.json", result)
    print(result["distinct"], "distinct states, three retry mutations detected")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    verify(parser.parse_args().out)
