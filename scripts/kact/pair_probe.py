"""Probe both extracted executables in a temporary HOME. Also runs inside a networkless guest."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def probe(directory, win=False, only=None):
    result = {}
    exe = ".exe" if win or sys.platform == "win32" else ""
    with tempfile.TemporaryDirectory() as tmp:
        env = {k: os.environ[k] for k in ("PATH", "SystemRoot", "WINDIR", "COMSPEC", "LD_LIBRARY_PATH")
               if k in os.environ}
        env.update(HOME=tmp, USERPROFILE=tmp, TMPDIR=tmp, TEMP=tmp, TMP=tmp, TERM="dumb", LANG="C.UTF-8",
                   ASTER_HOME=str(Path(tmp) / ".aster"), ASTER_LOG_FILE="0",
                   ASTER_DISABLE_GROK_ACCOUNT="1", ASTER_DISABLE_CURSOR_ACCOUNT="1", ASTER_DISABLE_CODEX_ACCOUNT="1")
        if win:
            env.update(WINEDEBUG="-all", WINEPREFIX=str(Path(tmp)/"wine"), WINEDLLOVERRIDES="mscoree,mshtml=")
        cwd = tmp
        if only == "aster":
            # Wine 10 uses its own clean profile inside the container's private tmpfs.
            # No host environment is forwarded to the guest.
            cwd = "/tmp"
            env = {key:os.environ[key] for key in ("PATH","HOME","WINEPREFIX","WINEDEBUG","WINEDLLOVERRIDES")}
        for name in ["aster"+exe, "aster-acp"+exe]:
            if only and name != only+exe:
                continue
            binary = directory / name
            args = ["/usr/lib/wine/wine64", binary] if win else [binary]
            values = {}
            for key in ["build-id", "version", "help"]:
                call = subprocess.run([*args, "--"+key], env=env, cwd=cwd, capture_output=True,
                                      stdin=subprocess.DEVNULL, timeout=90, check=True)
                data = call.stderr if key == "help" and name == "aster-acp"+exe else call.stdout
                if not data.strip() or len(data) > 256*1024:
                    raise ValueError(f"Empty or oversized response for {name} --{key}")
                values[key] = (hashlib.sha256(data).hexdigest() if key == "help"
                               else data.decode("utf-8").strip())
            result[name] = values
    return result


if __name__ == "__main__":
    mode = sys.argv[2] if len(sys.argv)>2 else ""
    only = {"wine-cli":"aster", "wine-acp":"aster-acp"}.get(mode)
    print(json.dumps(probe(Path(sys.argv[1]).resolve(), bool(only) or mode=="wine", only)))
