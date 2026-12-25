"""Create a disposable TypeScript service fixture with delayed stdio startup."""
import argparse
from pathlib import Path
import json
from toolchain import sha
from candidate import dump

# Resolve beside the fixture, never via a project-local node_modules search.
SOURCE = """#!/usr/bin/env node
import {appendFileSync} from 'node:fs';
import {setTimeout} from 'node:timers/promises';
const log = new URL('../../../startup.log', import.meta.url);
appendFileSync(log, 'started\\n');
await setTimeout(12100);
appendFileSync(log, 'released\\n');
await import('../../../upstream/cli.mjs');
"""


def setup(profile, dest):
    config = json.loads(profile.read_bytes())
    original = Path(config["lsp"]).resolve(strict=True)
    dest.mkdir(mode=0o700)
    modules = dest/"node_modules"
    bin_dir = modules/".bin"
    bin_dir.mkdir(parents=True)
    cli = modules/"typescript-language-server/lib/cli.mjs"
    cli.parent.mkdir(parents=True)
    cli.write_text(SOURCE)
    cli.chmod(0o700)
    (bin_dir/"typescript-language-server").symlink_to(cli.resolve())
    (bin_dir/"tsserver").symlink_to((original/"tsserver").resolve(strict=True))
    (modules/"typescript").symlink_to((original.parent/"typescript").resolve(strict=True))
    (cli.parent.parent/"package.json").symlink_to((original.parent/"typescript-language-server/package.json").resolve(strict=True))
    (dest/"upstream").mkdir()
    server = (original/"typescript-language-server").resolve(strict=True)
    (dest/"upstream/cli.mjs").symlink_to(server)
    config["lsp"] = str(bin_dir)
    dump(dest/"profile.json",config)
    dump(dest/"delay.json",dict(delay_ms=12100,wrapper=sha(cli),server=sha(server),
                               tsserver=sha(bin_dir/"tsserver"),script=sha(Path(__file__))))


if __name__=="__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("profile",type=Path)
    p.add_argument("dest",type=Path)
    args = p.parse_args()
    setup(args.profile,args.dest)
