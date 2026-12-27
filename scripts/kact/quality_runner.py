"""Local kact entry point for the isolated, offline quality lanes."""
import argparse
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from toolchain import ROOT, EXE

HERE = Path(__file__).resolve().parent
ACTIONS = ("inventory", "baseline", "browser", "terminal", "native", "acp", "sdk", "history", "soak",
           "all", "audit", "report")


def run(script, *args):
    subprocess.run([sys.executable, HERE / (script + ".py"), *args], cwd=ROOT, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=ACTIONS)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--pair", type=Path)
    parser.add_argument("--anchor", type=Path, default=os.environ.get("ASTER_K_ANCHOR") or None)
    parser.add_argument("--app", choices=("desktop", "work"), default="desktop")
    args = parser.parse_args()
    root = args.out.resolve()
    if not root.is_relative_to(ROOT/"target"):
        parser.error("quality output must be under target")
    root.mkdir(parents=True, exist_ok=True)
    temp = ROOT / ".orchestra/tmp"
    temp.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=temp) as scratch:
        # Keep parent checkout and account ACLs out of synthetic workspaces.
        (Path(scratch)/".aster").mkdir()
        (Path(scratch)/".aster/config.acl").write_bytes(b"")
        os.environ.update(TMPDIR=scratch, TEMP=scratch, TMP=scratch, GIT_CEILING_DIRECTORIES=scratch)
        if args.action == "sdk":
            run("quality", "sdk", "--out", root)
            run("sdk_checks", "--probe", root/"sdk"/("sdk-probe"+EXE), "--out", root/"sdk-checks")
            return
        pair = args.pair or Path(subprocess.check_output(
            [sys.executable, HERE/"local.py", "build"], cwd=ROOT, text=True).strip())
        pair = pair.resolve(strict=True)
        acp = pair/("aster-acp"+EXE)
        common = ["--acp", acp, "--out", root]
        todo = args.action
        if todo == "soak":
            run("quality_soak", acp, root/"soak")
            return
        if todo in ("baseline", "inventory", "all"):
            run("quality", "inventory", *common)
        if todo in ("baseline", "all"):
            run("interrupted_followup", acp)
            run("yolo_replay", acp)
        if todo in ("acp", "all"):
            run("quality", "acp", *common)
        if todo == "all":
            run("quality", "sdk", "--out", root)
            run("sdk_checks", "--probe", root/"sdk"/("sdk-probe"+EXE), "--out", root/"sdk-checks")
        if todo in ("native", "all"):
            if sys.platform != "darwin":
                parser.error("native AX requires macOS")
            # The bundle build regenerates dist. Build the embedded service
            # afterwards to keep both types of client on the same assets.
            for app in ("desktop", "work"):
                run("local", app, "--build-only")
        if todo in ("browser", "all"):
            for name in (("desktop", "work") if todo == "all" else (args.app,)):
                app = ROOT/"apps"/name
                pnpm = "pnpm.cmd" if os.name == "nt" else "pnpm"
                if todo == "browser":
                    subprocess.run([pnpm, "run", "build"], cwd=app/"apps/web", check=True)
                subprocess.run(["cargo", "build", "--locked", "-p", "aster-cli", "--all-features",
                                "--bin", "aster-client"], cwd=app, check=True)
            if todo == "all":
                run("desktop_recovery", "--pair", pair, "--out", root/"recovery.json")
                run("desktop_model_switch", "--pair", pair, "--out", root/"model-switch.json")
                run("desktop_checks", "--pair", pair, "--out", root/"desktop-checks")
        if todo in ("history", "all"):
            anchor = ["--anchor", args.anchor] if args.anchor else []
            run("quality_history", "--pair", pair, "--out", root/"full", *anchor)
        if todo in ("browser", "terminal", "all"):
            app = dict(browser=args.app, terminal="tui", all="all")[todo]
            dest = root/("bombadil" if app == "all" else "bombadil-"+app)
            run("bombadil", "--pair", pair, "--out", dest, "--app", app)
        if todo in ("native", "all"):
            run("bombadil_native", "--pair", pair, "--out", root/"native")
        if todo in ("audit", "all", "report"):
            from quality_report import check_desktop_transitions
            check_desktop_transitions(root, pair)
            run("desktop_checks", "--pair", pair, "--out", root/"desktop-checks", "--audit")
            run("quality", "audit", *common)
            run("sdk_checks", "--probe", root/"sdk"/("sdk-probe"+EXE), "--out", root/"sdk-checks", "--audit")
            run("bombadil", "--audit", root/"bombadil")
            run("bombadil_native", "--pair", pair, "--out", root/"native", "--audit")
            run("quality_report", "--out", root, "--pair", pair)


if __name__ == "__main__":
    main()
