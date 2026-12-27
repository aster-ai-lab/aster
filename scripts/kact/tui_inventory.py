"""Snapshot the Rust pager's real registries and a verified local reference pair."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile

from cli_archive import binaries
from cli_pair import fingerprint
from contracts import rust_options
from toolchain import ROOT, TARGET, sha


def capture(anchor, pair):
    receipt = json.loads((pair / "pair.json").read_bytes())
    manifest = pair / "cli-input.json"
    paths = (pair / "sources.bin").read_bytes().decode().split("\0")
    if paths.pop() or paths != sorted(set(paths)) or receipt["target"] != TARGET:
        raise ValueError("Invalid local pair inputs")
    if sha(manifest) != receipt["input_manifest_sha256"]:
        raise ValueError("Reference manifest changed")
    inputs = json.loads(manifest.read_bytes())
    if any(sha(ROOT / p) != digest for p, digest in inputs["k_sources"].items()):
        raise ValueError("Freeze the reference before editing its K inputs")
    identity = receipt["build_id"]
    if identity.split(":")[:2] != ["aster-cli-pair-v1", fingerprint(paths)]:
        raise ValueError("Rust client inputs changed")
    hashes = {}
    for key, name in zip(("aster", "acp"), binaries(TARGET), strict=True):
        exe = pair / "bin" / name
        hashes[name] = sha(exe)
        if (hashes[name] != receipt[key]["sha256"] or
                subprocess.check_output([exe, "--build-id"], text=True, timeout=30).strip() != identity):
            raise ValueError("Unmatched reference executable")
    opts = rust_options(anchor, "aster", dependencies={"aster_pager", "clap", "serde_json"})
    opts.remove("--test")
    source = ROOT / "k/verification/tui/inventory.rs"
    with tempfile.TemporaryDirectory() as folder:
        observer = Path(folder) / "inventory"
        subprocess.run([*opts, source, "-o", observer], cwd=ROOT, check=True)
        registry = json.loads(subprocess.check_output([observer], cwd=ROOT))
    return dict(schema="aster.tui.inventory.v1", target=TARGET, build_id=identity,
                head=subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip(),
                executables=hashes, observer_source=sha(source), anchor=sha(anchor),
                source_list_sha256=sha(pair / "sources.bin"), client_inputs=len(paths),
                k_inputs=len(inputs["k_sources"]), manifest_sha256=sha(manifest),
                k_digest=inputs["k_digest"], compiler=inputs["compiler"], **registry)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("anchor", type=Path)
    parser.add_argument("pair", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    report = capture(args.anchor, args.pair)
    with args.output.open("x", encoding="utf-8", newline="\n") as file:
        json.dump(report, file, ensure_ascii=False, indent=2)
        file.write("\n")
    print(len(report["cli"]["children"]), "commands,", len(report["slash"]), "slash entries")
