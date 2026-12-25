"""Verify bounded frame delivery and require the old EOF behavior to fail."""
import argparse
from pathlib import Path
import tempfile

import formal


def verify(out):
    out.mkdir(parents=True)
    source = formal.MODEL
    with tempfile.TemporaryDirectory() as tmp:
        control = Path(tmp)
        for name in ("FrameDrain.tla", "FrameDrain.cfg"):
            data = (source / name).read_text()
            (control / name).write_text(data.replace("FlushPartial = FALSE", "FlushPartial = TRUE"))
        try:
            formal.MODEL = control
            formal.model_check(control, "FrameDrain", "FlushPartial negative control")
        except ValueError:
            log = (control / "FrameDrain.log").read_text()
            marker = "Error: Invariant ExactlyOnce is violated."
            if marker not in log or "State 3: <Close " not in log:
                raise
            trace = log[log.index(marker):].split("states generated")[0].rsplit("\n", 1)[0]
            (out / "mutant.txt").write_text(trace + "\n")
        else:
            raise ValueError("TLC missed the partial frame mutation")
        finally:
            formal.MODEL = source
    result = formal.model_check(out, "FrameDrain",
                                "9 bytes, frame cap 3 incl LF, queue 2, weak fairness for drain and EOF")
    result.update(flush_partial_counterexample=formal.sha(out / "mutant.txt"),
                  runner=formal.sha(Path(__file__)), release_eligible=False)
    formal.dump(out / "report.json", result)
    print(result["distinct"], "distinct states, partial frame mutation detected")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    verify(parser.parse_args().out)
