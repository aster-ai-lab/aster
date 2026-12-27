"""Check bounded TLA+ models and replay the editor and agent routing prefixes in K.

The legacy models have no refinement link to the executable. TuiFollowup
observes only draft UTF-8 bytes, cursor byte offset, queue focus and ordered queued messages
while a turn remains active. An optional Cargo test anchor adds a comparison
with the pager's TextArea for editing operations only. AgentRouting covers
authorization and delivery for one reused socket slot and one deferred RPC.
It does not check the network, framing, concurrent readers or scheduling. No PTY,
rendering, time, multiline, history, dialog or unbounded equivalence claim.
"""
import argparse
import hashlib
from itertools import product
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

from candidate import dump, source_identity
from contracts import rust_options
from formal import TLC_SHA, TOOLS, tlc_counts
from ktui_source import SHA256
from toolchain import EXE, ROOT, TARGET, install, sha
from tui_pair import PAGER_ASSETS, prepare


VERIFY = ROOT / "k/verification/tui"
LEGACY = ROOT / "specs/tla"
MODELS = ("TerminalFormSubmission", "TuiHistoryReflow", "TuiInlineBounds",
          "TuiMouseTargets", "TuiResumeRetry", "TuiSearchMailbox",
          "TuiSidecarBackpressure", "TuiStickyGeometry", "TuiToolResultReplay")
MODEL = "TuiFollowup"
ROUTING = "AgentRouting"
ROUTE_KEYS = "HQBDCNR"
ROUTE_FIELDS = ("serial", "active", "pending", "source", "target")
BOUND = 5
GLYPHS = {"A": "a", "I": "界", "G": "e\u0301", "X": "e"}
EDITOR = "AIGLRBD"
KEYS = EDITOR + "EUXPS"


def traces(keys):
    for n in range(BOUND + 1):
        for letters in product(keys, repeat=n):
            yield "".join(letters)


def parse_graph(path, routing=False):
    """Check complete TLC projections before comparing the production probes."""
    table = {}
    for index, block in enumerate(path.read_text("utf-8").strip().split("\n\n"), 1):
        header, *lines = block.splitlines()
        if header != f"State {index}:" or len(lines) != 6:
            raise ValueError("Incomplete TLC state")
        fields = {}
        for line in lines:
            name, sep, body = line.partition(" = ")
            if not name.startswith("/\\ ") or not sep:
                raise ValueError("Invalid TLC variable")
            if routing and name[3:] in ROUTE_FIELDS:
                if not body.isascii() or not body.isdecimal():
                    raise ValueError("Invalid TLC generation")
                fields[name[3:]] = int(body)
            elif name in ("/\\ mode", "/\\ focus"):
                fields[name[3:]] = json.loads(body)
            elif body.startswith("<<") and body.endswith(">>"):
                fields[name[3:]] = json.loads(body.replace("<<", "[").replace(">>", "]"))
            else:
                raise ValueError("Invalid TLC sequence")
        expected = {"trace", *ROUTE_FIELDS} if routing else {"trace", "left", "right", "queued", "mode", "focus"}
        if fields.keys() != expected:
            raise ValueError("Unexpected TLC projection")
        trace = "".join(fields["trace"])
        if trace in table or list(trace) != fields["trace"]:
            raise ValueError("Ambiguous TLC trace")
        if routing:
            table[trace] = tuple(fields[field] for field in ROUTE_FIELDS)
            continue
        left, right = ("".join(GLYPHS[s] for s in fields[field]) for field in ("left", "right"))
        # The finite input language contains no pipe glyph.
        queued = "|".join("".join(GLYPHS[s] for s in item) for item in fields["queued"])
        focus = fields["focus"]
        mode = fields["mode"] + (f":{focus}" if focus else "")
        table[trace] = len(left.encode()), left + right, queued, mode
    if table.keys() != set(traces(ROUTE_KEYS if routing else KEYS)):
        raise ValueError("TLC graph does not cover the exact bounded input language")
    return table


def tlc(directory, java, jar, name, mutate=False):
    model = directory / (name + "-mutant" if mutate else name)
    model.mkdir()
    root = VERIFY if name in (MODEL, ROUTING) else LEGACY
    for ext in (".tla", ".cfg"):
        shutil.copyfile(root / (name + ext), model / (name + ext))
    source = model / (name + ".tla")
    if mutate:
        original = source.read_text("utf-8")
        if name == ROUTING:
            # A socket handle alone does not identify the original connection.
            pattern = " /\\ pending = active"
            replacement = ""
        else:
            # Saving incorrectly leaves a second copy in the composer.
            pattern = "Saving(k) -> <<<<>>, <<>>, Saved>>"
            replacement = "Saving(k) -> <<left, right, Saved>>"
        if original.count(pattern) != 1:
            raise ValueError(f"The {name} mutation no longer applies")
        source.write_text(original.replace(pattern, replacement), encoding="utf-8")
    result = dict(tla_sha256=sha(source), cfg_sha256=sha(model / (name + ".cfg")))
    # Isolate TLC's extracted modules from the concurrent backend proofs.
    cmd = [java, f"-Djava.io.tmpdir={model.resolve()}", "-XX:+UseParallelGC", "-Xmx512m", "-cp", jar, "tlc2.TLC",
           "-workers", "1", "-fp", "0", "-seed", "1", "-config", name + ".cfg"]
    if name in (MODEL, ROUTING) and not mutate:
        cmd.extend(["-dump", "states.txt"])
    proc = subprocess.run([*cmd, source.name], cwd=model, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          timeout=240, encoding="utf-8")
    if mutate:
        invariant = "NoCrossDelivery" if name == ROUTING else "NoDuplication"
        witnesses = [a + "NC" + b + "R" for a, b in product("HQ", repeat=2)] if name == ROUTING else ["AEUEE"]
        trace = next((t for t in witnesses if "/\\ trace = <<" + json.dumps(list(t))[1:-1] + ">>" in proc.stdout), None)
        if proc.returncode != 12 or f"Error: Invariant {invariant} is violated." not in proc.stdout or not trace:
            raise ValueError(f"TLC did not detect the expected {invariant} counterexample")
        return dict(**result, counterexample=trace, violated=invariant, exit_code=proc.returncode)
    if proc.returncode:
        raise ValueError(f"{name} TLC failure {proc.returncode}\n{proc.stdout[-1800:]}")
    return dict(**result, **tlc_counts(proc.stdout))


def build_k(directory):
    project = directory / "k"
    compiler = install()
    sources, digest = source_identity()
    for path in (*PAGER_ASSETS, "k/packages/aster_js/.gitignore"):
        sources[path] = sha(ROOT / path)
    lock = prepare(project, compiler, sources)
    probe = project / "state_probe.k"
    shutil.copyfile(VERIFY / probe.name, probe)
    binary = directory / ("state-k" + EXE)
    subprocess.run([compiler, "build", probe, "--offline", "-O0", "-o", binary], cwd=project,
                   check=True, timeout=300)
    return binary, dict(source_sha256=sha(probe), compiler_sha256=sha(compiler), ktui_archive_sha256=SHA256,
                        k_digest=digest, lock_sha256=lock, binary_sha256=sha(binary),
                        production={p: s for p, s in sources.items() if p.startswith("k/packages/aster_tui/")
                                    or p in {"k/apps/aster-acp/transport.k", "k/apps/aster-acp/websocket.k",
                                             "k/packages/aster_core/policy.k"}})


def build_rust(directory, anchor):
    # TextArea is a transitive Cargo dependency. Follow the pager's recorded
    # fingerprint instead of picking a similarly named rlib in target/deps.
    anchor = anchor.resolve(strict=True)
    opts = rust_options(anchor, "aster", dependencies={"aster_pager"})
    opts.remove("--test")
    pager, = [Path(arg.split("=", 1)[1]) for arg in opts if arg.startswith("aster_pager=")]
    folder = anchor.parent.parent / ".fingerprint"
    suffix = pager.stem.rsplit("-", 1)[1]
    fp = folder / ("aster-pager-" + suffix) / "lib-aster_pager.json"
    name = "aster_ratatui_textarea"
    checksum, = [s for _, dep, _, s in json.loads(fp.read_bytes())["deps"] if dep == name]
    recorded = checksum.to_bytes(8, "little").hex()
    library, = [anchor.parent / ("lib" + name + "-" + file.parent.name.rsplit("-", 1)[1] + ".rlib")
                for file in folder.glob("aster-ratatui-textarea-*/lib-" + name)
                if file.read_text("utf-8").strip() == recorded]
    source = VERIFY / "state_probe.rs"
    binary = directory / ("state-rust" + EXE)
    subprocess.run([*opts, "--extern", f"{name}={library}", source, "-o", binary],
                   cwd=ROOT, timeout=180, check=True)
    return binary, dict(anchor_sha256=sha(anchor), pager_fingerprint_sha256=sha(fp),
                        textarea_sha256=sha(library), source_sha256=sha(source), binary_sha256=sha(binary))


def compare(table, keys, output):
    rows = output.decode("utf-8").splitlines()
    correct = 0
    mismatch = None
    states = set()
    for trace, line in zip(traces(keys), rows, strict=True):
        if keys == ROUTE_KEYS:
            label, *fields = line.split("\t")
            if (label != "@" + trace or len(fields) != len(ROUTE_FIELDS)
                    or not all(f.isascii() and f.isdecimal() for f in fields)):
                raise ValueError("Out-of-order or malformed agent routing probe")
            observed = tuple(map(int, fields))
        else:
            label, cursor, draft, queue, mode = line.split("\t")
            if label != "." + trace or not cursor.isascii() or not cursor.isdecimal():
                raise ValueError("Out-of-order or malformed probe output")
            observed = int(cursor), draft, queue, mode
        states.add(observed)
        if observed == table[trace]:
            correct += 1
        elif mismatch is None:
            mismatch = dict(trace=trace, expected=table[trace], observed=observed)
    return dict(prefixes=len(rows), distinct_observed=len(states), matched=correct,
                mismatch_count=len(rows) - correct, shortest_counterexample=mismatch)


def replay(binary, table, keys):
    tag = "@" if keys == ROUTE_KEYS else "."
    data = "".join(f"{tag}{trace}\n" for trace in traces(keys)).encode()
    rows = subprocess.check_output([binary], input=data, timeout=120)
    return dict(input_sha256=hashlib.sha256(data).hexdigest(), output_sha256=hashlib.sha256(rows).hexdigest(),
                **compare(table, keys, rows))


def verify(directory, report, anchor):
    default = TOOLS / "temurin/Contents/Home/bin/java"
    java = os.environ.get("ASTER_JAVA", str(default) if default.is_file() else "java")
    jar = Path(os.environ.get("ASTER_TLA_JAR", TOOLS / "tla2tools-1.7.4.jar")).resolve(strict=True)
    if sha(jar) != TLC_SHA:
        raise ValueError("Unexpected TLA+ tools archive")
    report["tlc"] = dict(sha256=TLC_SHA, workers=1, fp=0, seed=1)
    if {p.stem for p in LEGACY.glob("Tui*.tla")} != set(MODELS[1:]):
        raise ValueError("TUI model inventory changed")
    if {p.stem for p in VERIFY.glob("*.tla")} != {MODEL, ROUTING}:
        raise ValueError("Production state model inventory changed")
    for name in (*MODELS, MODEL, ROUTING):
        report["models"][name] = tlc(directory, java, jar, name)
    report["mutation"] = tlc(directory, java, jar, MODEL, mutate=True)
    report["routing_mutation"] = tlc(directory, java, jar, ROUTING, mutate=True)
    routing = parse_graph(directory / ROUTING / "states.txt.dump", routing=True)
    if len(routing) != report["models"][ROUTING]["distinct"]:
        raise ValueError("Incomplete agent routing state dump")
    table = parse_graph(directory / MODEL / "states.txt.dump")
    if len(table) != report["models"][MODEL]["distinct"]:
        raise ValueError("Incomplete state dump")
    report["projection"] = dict(model=MODEL, bound=BOUND, glyphs=GLYPHS, editor_keys=EDITOR, keys=KEYS,
                                prefixes=len(table), transitions=len(table) - 1,
                                distinct_states=len(set(table.values())))
    binary, info = build_k(directory)
    report["k"] = dict(**info, **replay(binary, table, KEYS))
    report["routing"] = dict(model=ROUTING, bound=BOUND, keys=ROUTE_KEYS, fields=ROUTE_FIELDS,
                             binary_sha256=info["binary_sha256"], **replay(binary, routing, ROUTE_KEYS))
    if anchor:
        binary, info = build_rust(directory, anchor)
        report["rust_editor"] = dict(**info, **replay(binary, table, EDITOR))
    if (report["k"]["mismatch_count"] or report["routing"]["mismatch_count"]
            or (anchor and report["rust_editor"]["mismatch_count"])):
        raise ValueError("Probe diverged from TLC. Inspect the shortest counterexample.")
    if source_identity()[1] != report["k"]["k_digest"]:
        raise ValueError("K inputs changed during replay")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--anchor", type=Path, help="Cargo tui_913_real_llm test executable")
    args = parser.parse_args()
    args.out.mkdir(parents=True)
    report = dict(schema="aster.k.tui-state.v1", scope=__doc__, target=TARGET, driver_sha256=sha(Path(__file__)),
                  models={}, rust_editor=None, release_eligible=False, passed=False)
    try:
        with tempfile.TemporaryDirectory(dir=ROOT / "target") as tmp:
            verify(Path(tmp), report, args.anchor)
        report["passed"] = True
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        report["error"] = str(error)
        raise SystemExit(f"Bounded TUI check failed: {error}") from error
    finally:
        dump(args.out / "report.json", report)
    print(json.dumps(report["projection"], ensure_ascii=False))


if __name__ == "__main__":
    main()
