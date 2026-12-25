"""Run installed CLI pairs on a compatible host or a networkless guest."""
import json
import re
from pathlib import Path
import subprocess
import tomllib

import cli_archive as archive
from pair_probe import probe
from toolchain import ROOT, TARGET, engine_version, sha


VERSION = tomllib.loads((ROOT/"apps/aster/Cargo.toml").read_text())["package"]["version"]
ENGINE = engine_version()
PROBE = Path(__file__).with_name("pair_probe.py").resolve()


def checked(ok, why):
    if not ok:
        raise ValueError(why)


CLI_WINE = ROOT / ".kact/wine-cli.Dockerfile"


def cli_wine_image():
    # bcryptprimitives.dll is a system import of the unmodified TUI.
    image = subprocess.check_output(["docker", "build", "--platform", "linux/amd64", "--quiet", "-"],
                                    input=CLI_WINE.read_bytes(), timeout=900).decode("ascii").strip()
    checked(re.fullmatch(r"sha256:[0-9a-f]{64}", image), "Invalid CLI guest image")
    return image


def runtime(target, folder, stamp, *, distribution=False):
    runner = dict(host=TARGET, script=sha(PROBE), native=target == TARGET)
    if target == TARGET or (distribution and TARGET.startswith("linux-") and target == TARGET + "-musl"):
        runner["native"] = True
        values = probe(folder)
    elif distribution:
        # Offline foreign builds cannot supply native evidence. Never create a
        # probe result based on an archive manifest or an emulator.
        for name in archive.binaries(target):
            if stamp.encode() not in (folder / name).read_bytes():
                raise ValueError(f"Missing embedded build identity in {name}")
        runner["mode"] = "native-required"
        return dict(runner=runner, probes={})
    elif target == "darwin-x64" and TARGET == "darwin-arm64":
        runner["mode"] = "translated"
        values = probe(folder)
    elif target.startswith("linux-") or target == "win32-x64":
        from linux_runtime import IMAGE, WINE, wine_image
        wine = target == "win32-x64"
        arch = "linux/arm64" if "arm64" in target else "linux/amd64"
        image = cli_wine_image() if wine else IMAGE
        runner.update(mode="container", image=image, platform=arch)
        tmp = "rw,nosuid,nodev,mode=0700,uid=65534,gid=65534,size=1400m"
        command = ["docker", "run", "--rm", "--platform", arch, "--network", "none",
                   "--user", "65534:65534", "--cap-drop", "ALL", "--read-only", "--pids-limit=180",
                   "--security-opt", "no-new-privileges", "--memory=2g", "--tmpfs", "/tmp:"+tmp,
                   "--mount", f"type=bind,src={folder},dst=/opt/bin,readonly",
                   "--mount", f"type=bind,src={PROBE},dst=/opt/probe.py,readonly"]

        def guest(container, *options):
            args = [*command, container, "python3", "-I", "/opt/probe.py", "/opt/bin", *options]
            return json.loads(subprocess.check_output(args, stdin=subprocess.DEVNULL, timeout=300))

        if wine:
            # On Apple Silicon the TUI needs Wine 10's bcryptprimitives.dll,
            # while Wine 10 under Rosetta fails on the Zig-linked K executable.
            agent_image = wine_image()
            runner.update(mode="wine64-separate", recipe=sha(CLI_WINE), agent_image=agent_image,
                          agent_recipe=sha(WINE), same_guest=False)
            cli = guest(image, "wine-cli")
            agent = guest(agent_image, "wine-acp")
            checked(set(cli)=={"aster.exe"} and set(agent)=={"aster-acp.exe"}, "Missing Windows probe")
            values = cli | agent
        else:
            values = guest(image)
    else:
        raise ValueError(f"No local execution route for {target}, use the native runner")
    tui, acp = archive.binaries(target)
    checked(set(values) == {tui, acp} and all(v["build-id"] == stamp for v in values.values()), "Unmatched installed pair")
    checked(values[acp]["version"] == ENGINE and values[tui]["version"].split()[:2] == ["aster", VERSION],
            "Wrong CLI or ACP version")
    checked(sha(PROBE) == runner["script"], "Probe changed")
    return dict(runner=runner, probes=values)
