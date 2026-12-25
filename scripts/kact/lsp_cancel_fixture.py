"""Pause the first TS2304 publication until the test has sent session/cancel."""
import argparse
import json
from pathlib import Path

from candidate import dump
import lsp_revision_fixture
from toolchain import sha


# Preserve all live server frames. Only signal the isolated controller when a
# non-empty diagnostic for the known fixture is ready to be sent.
def launcher():
    source = lsp_revision_fixture.SOURCE.replace(
        "import {appendFileSync}", "import {appendFileSync, existsSync}")
    start = source.index("      const old =")
    end = source.index("    }\n    ok = write(frame)", start)
    return source[:start] + r"""      const ready = new URL('../../../ready', import.meta.url);
      const release = new URL('../../../release', import.meta.url);
      appendFileSync(ready, 'ready\n');
      const gate = new Int32Array(new SharedArrayBuffer(4));
      const limit = Date.now() + 5000;
      while (!existsSync(release) && Date.now() < limit) Atomics.wait(gate, 0, 0, 10);
      appendFileSync(log, JSON.stringify({released:existsSync(release)})+'\n');
""" + source[end:]


def setup(profile, dest):
    lsp_revision_fixture.setup(profile, dest)
    cli = dest / "node_modules/typescript-language-server/lib/cli.mjs"
    cli.write_text(launcher())
    meta = dest / "fixture.json"
    info = json.loads(meta.read_bytes())
    del info["injected_version"]
    info.update(wrapper=sha(cli), script=sha(Path(__file__)),
                template=sha(Path(lsp_revision_fixture.__file__)), wait_ms=5000)
    dump(meta, info)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("profile", type=Path)
    parser.add_argument("dest", type=Path)
    args = parser.parse_args()
    setup(args.profile, args.dest)
