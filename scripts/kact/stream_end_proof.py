"""Check terminal SSE settlement under cancellation, timeout and surplus data."""
import argparse
from pathlib import Path
import tempfile

import formal


def verify(out):
    out.mkdir(parents=True)
    source = Path(__file__).resolve().parents[2] / "verification/k-stream"
    original = formal.MODEL
    traces = {}
    try:
        for fault, invariant in (("deadline", "Budget"), ("payload", "Isolation"),
                                 ("retry", "Isolation"), ("cancel", "Cancelled")):
            with tempfile.TemporaryDirectory() as tmp:
                control = Path(tmp)
                for name in ("StreamEnd.tla", "StreamEnd.cfg"):
                    data = (source / name).read_text()
                    (control / name).write_text(data.replace('Fault = "none"', f'Fault = "{fault}"'))
                formal.MODEL = control
                try:
                    formal.model_check(control, "StreamEnd", fault)
                except ValueError:
                    log = (control / "StreamEnd.log").read_text()
                    marker = f"Error: Invariant {invariant} is violated."
                    if marker not in log or 'State 2:' not in log:
                        raise
                    trace = log[log.index(marker):].split("states generated")[0].rsplit("\n", 1)[0]
                    path = out / (fault + ".txt")
                    path.write_text(trace + "\n")
                    traces[fault] = formal.sha(path)
                else:
                    raise ValueError(f"Missed stream fault {fault}")
        formal.MODEL = source
        result = formal.model_check(out, "StreamEnd",
                                    "One completed SSE message, one optional read, cap 3 ticks, 0-4 remaining, weak fairness for progress")
    finally:
        formal.MODEL = original
    result.update(counterexamples=traces, runner=formal.sha(Path(__file__)), release_eligible=False)
    formal.dump(out / "report.json", result)
    print(result["distinct"], "distinct states, four stream mutations detected")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    verify(parser.parse_args().out)
