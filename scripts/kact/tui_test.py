"""Run the isolated K client tests and native terminal probes on a local candidate."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from candidate import dump, source_identity
from cli_archive import EMBEDDING, binaries, metadata
from stage_cli import read
from toolchain import EXE, ROOT, TARGET, install, sha
from tui_pair import prepare


def verify(directory, out=None, *, ktui_screen=False):
    if not ktui_screen and (not os.getenv("TUI_ANCHOR") or not Path(os.environ["TUI_ANCHOR"]).is_file()):
        raise ValueError("Set TUI_ANCHOR to the Cargo tui_913_real_llm test executable for VT replay")
    if out:
        out.mkdir(parents=True)
    suites = {}
    receipt = read(directory / "pair.json")
    manifest = directory / "cli-input.json"
    if (receipt["schema"] != "aster.k.tui-pair.v1" or receipt["target"] != TARGET
            or sha(manifest) != receipt["input_sha256"]):
        raise ValueError("Expected a matching native K TUI candidate")
    inputs = read(manifest)
    sources = inputs["sources"]
    if (any(sha(ROOT / path) != pin for path, pin in sources.items())
            or source_identity()[1] != inputs["k_digest"]):
        raise ValueError("Stale candidate sources")
    compiler = install()
    if sha(compiler) != inputs["compiler"]:
        raise ValueError("Compiler mismatch")
    folder = directory / "bin"
    client, agent = (folder / name for name in binaries(TARGET))
    meta = metadata(TARGET, receipt["build_id"], receipt["binaries"])
    expected = set(meta) | {client.name, agent.name, "embedding"} | set(EMBEDDING)
    members = list(folder.rglob("*"))
    if (folder.is_symlink() or any(item.is_symlink() for item in members)
            or {item.relative_to(folder).as_posix() for item in members} != expected
            or any((folder / name).read_bytes() != data for name, data in meta.items())
            or any(sha(folder / name) != digest for name, digest in EMBEDDING.items())):
        raise ValueError("Candidate bundle or metadata mismatch")
    for exe in (client, agent):
        if (exe.is_symlink() or sha(exe) != receipt["binaries"][exe.name] or
                subprocess.check_output([exe, "--build-id"], timeout=15, text=True).strip() != receipt["build_id"]):
            raise ValueError("Candidate identity mismatch")
    with tempfile.TemporaryDirectory(dir=ROOT / "target") as tmp:
        project = Path(tmp) / "k"
        if prepare(project, compiler, sources) != inputs["client_lock_sha256"]:
            raise ValueError("Client dependency lock changed")
        node = Path("crates/use/tool-acquire/src/http/node/testdata")
        shutil.copytree(ROOT / node, project.parent / node)
        checks = ROOT / "k/verification"
        for test in ("tui/editor_test.k", "tui/input_test.k", "tui/queue_test.k",
                     "tui/headless_test.k", "tui/usage_test.k", "tui/dispatch_test.k",
                     "tui/prompt_test.k",
                     "acp_client/main.k", "terminal/main.k"):
            dest = project / "verification" / test
            dest.parent.mkdir(exist_ok=True, parents=True)
            shutil.copyfile(checks / test, dest)
        notices = subprocess.check_output([client, "--third-party-notices"], timeout=15)
        for notice in ("LICENSE", "PALETTE-LICENSE.txt", "RATATUI-LICENSE.txt", "UNICODE-LICENSE.txt"):
            if (project / "packages/ktui" / notice).read_bytes() not in notices:
                raise ValueError(f"Missing KTUI notice {notice}")
        for name in ("editor", "input", "queue", "headless", "usage", "prompt", "dispatch"):
            # libtcc cannot assemble the AudioToolbox .linker_option on Darwin.
            native = TARGET.startswith("darwin") or name in ("dispatch", "queue")
            extra = ["--build", "-O0", "--debug"] if native else ["--debug"]
            test = subprocess.run([compiler, "test", f"verification/tui/{name}_test.k", *extra,
                                   "--require-tests", "--timeout", "240", "--json"], cwd=project,
                                  stdout=subprocess.PIPE)
            print(test.stdout.decode("utf-8"), end="", flush=True)
            test.check_returncode()
            summary = json.loads(test.stdout)
            if not summary["ok"] or summary["failed"] or summary["skipped"] or not summary["passed"]:
                raise ValueError("Incomplete K tests")
            suites[name] = summary["passed"]
        # Keep the actual candidate immutable. Discover a real sibling from the test executable.
        shutil.copy2(agent, Path(tmp) / agent.name)
        shutil.copytree(agent.parent / "embedding", Path(tmp) / "embedding")
        for name, driver in (("acp_client", "smoke.py"), ("terminal", "pty_checks.py")):
            if name == "terminal" and os.name != "posix":
                raise ValueError("POSIX PTY probes unavailable, native console tests outstanding")
            probe = Path(tmp) / (name + EXE)
            subprocess.run([compiler, "build", f"verification/{name}/main.k", "--offline", "-o", probe],
                           cwd=project, check=True)
            subprocess.run([sys.executable, checks / name / driver, probe], cwd=ROOT, check=True)
        screen = ["--ktui-screen"] if ktui_screen else []
        subprocess.run([sys.executable, checks / "terminal/chat_checks.py", *screen, client], cwd=ROOT, check=True)
        trace = Path(tmp) / "slash.json"
        subprocess.run([sys.executable, checks / "terminal/slash_checks.py", *screen, client, trace], cwd=ROOT, check=True)
        subprocess.run([sys.executable, checks / "terminal/registry_checks.py", client], cwd=ROOT, check=True)
        if out:
            if source_identity()[1] != inputs["k_digest"] or any(
                    sha(folder / name) != pin for name, pin in receipt["binaries"].items()):
                raise ValueError("Candidate changed during verification")
            dump(out / "report.json", dict(schema="aster.k.tui-test.v1", build_id=receipt["build_id"],
                 k_digest=inputs["k_digest"], suites=suites, probes_passed=True, slash=read(trace),
                 observer="ktui-screen" if ktui_screen else "vt-replay",
                 release_eligible=False))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--out", type=Path)
    parser.add_argument("--ktui-screen", action="store_true", help="inspect synchronized K frames directly")
    args = parser.parse_args()
    verify(args.directory.resolve(strict=True), args.out, ktui_screen=args.ktui_screen)
