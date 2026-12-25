"""Check bounded source validation and three independently weakened readers."""
import argparse
from pathlib import Path
import tempfile

import formal


def verify(out):
    out.mkdir(parents=True)
    source = Path(__file__).resolve().parents[2] / "verification/k-memory"
    original = formal.MODEL
    traces = {}
    try:
        for skip in ("identity", "content", "eof"):
            with tempfile.TemporaryDirectory() as tmp:
                control = Path(tmp)
                for name in ("SourcePin.tla", "SourcePin.cfg"):
                    data = (source / name).read_text()
                    (control / name).write_text(data.replace('Skip = "none"', f'Skip = "{skip}"'))
                formal.MODEL = control
                try:
                    formal.model_check(control, "SourcePin", skip)
                except ValueError:
                    log = (control / "SourcePin.log").read_text()
                    marker = "Error: Invariant Sound is violated."
                    if marker not in log or 'phase = "reuse"' not in log:
                        raise
                    trace = log[log.index(marker):].split("states generated")[0].rsplit("\n", 1)[0]
                    path = out / (skip + ".txt")
                    path.write_text(trace + "\n")
                    traces[skip] = formal.sha(path)
                else:
                    raise ValueError(f"Missed missing {skip} check")
        formal.MODEL = source
        result = formal.model_check(out, "SourcePin",
                                    "one pinned source, two inodes, six contents, cooperative writers")
    finally:
        formal.MODEL = original
    result.update(counterexamples=traces, runner=formal.sha(Path(__file__)), release_eligible=False)
    formal.dump(out / "report.json", result)
    print(result["distinct"], "distinct states, three reader mutations detected")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    verify(parser.parse_args().out)
