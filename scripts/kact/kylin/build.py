"""Run the frozen native K pair builder inside the Kylin guest."""
import os
from pathlib import Path
import subprocess
import sys

work = Path.cwd()
sys.path.insert(0, str(work / "src/scripts/kact"))
import candidate
import toolchain
import tui_pair

# Do not change the pinned compiler file or the library search path of any
# compiler child (notably gcc), the verification tools, or the product.
compiler = toolchain.STORE / f"klang-v{toolchain.VERSION}-linux-x64-verified/k"
libs = work / "runtime/lib/x86_64-linux-gnu"


class KylinCommands:
    check_output = staticmethod(subprocess.check_output)

    @staticmethod
    def run(args, **options):
        if Path(args[0]) == compiler:
            print("K", *args[1:], flush=True)
            options["env"] = dict(os.environ, K_STDLIB=str(compiler.parent / "stdlib"),
                                  K_TCCLIB=str(compiler.parent / "tcclib"),
                                  K_CC=str(work / "cc"), C_INCLUDE_PATH=str(work / "gcc9"))
            args = [libs / "ld-linux-x86-64.so.2", "--library-path", libs,
                    "--argv0", compiler, *args]
        return subprocess.run(args, **options)


if __name__ == "__main__":
    if toolchain.TARGET != "linux-x64" or "LD_LIBRARY_PATH" in os.environ:
        sys.exit("Expected a clean native Linux x86_64 guest")
    # Limit the loader adapter to the three modules invoking k. The same
    # installer, lock checks, identity calculation and native tests still run.
    for module in (candidate, toolchain, tui_pair):
        module.subprocess = KylinCommands
    print(tui_pair.candidate(work / "candidate"))
