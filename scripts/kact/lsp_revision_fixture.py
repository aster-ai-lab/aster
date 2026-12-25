"""Prepend an obsolete empty diagnostic to the real server's TS2304 notice."""
import argparse
import json
from pathlib import Path

import symbol_delay
from candidate import dump
from toolchain import sha

SOURCE = r"""#!/usr/bin/env node
import {appendFileSync} from 'node:fs';
const log = new URL('../../../trace.jsonl', import.meta.url);
const write = process.stdout.write.bind(process.stdout);
let buf = Buffer.alloc(0);
process.stdout.write = function(chunk, encoding, callback) {
  buf = Buffer.concat([buf, Buffer.from(chunk)]);
  let ok = true;
  for (;;) {
    const end = buf.indexOf('\r\n\r\n');
    if (end < 0) break;
    const n = Number(/Content-Length:\s*(\d+)/i.exec(buf.subarray(0, end).toString())[1]);
    const next = end + 4 + n;
    if (buf.length < next) break;
    const frame = buf.subarray(0, next);
    buf = buf.subarray(next);
    const msg = JSON.parse(frame.subarray(end + 4).toString());
    if (msg.method === 'textDocument/publishDiagnostics' &&
        msg.params.diagnostics.some(d => d.code === 2304)) {
      const old = JSON.stringify({...msg, params: {...msg.params, version: -1, diagnostics: []}});
      ok = write('Content-Length: ' + Buffer.byteLength(old) + '\r\n\r\n' + old) && ok;
      appendFileSync(log, JSON.stringify({injected: -1, current: msg.params.version ?? null,
                                         count: msg.params.diagnostics.length}) + '\n');
    }
    ok = write(frame) && ok;
  }
  const done = typeof encoding === 'function' ? encoding : callback;
  if (done) queueMicrotask(done);
  return ok;
};
await import('../../../upstream/cli.mjs');
"""


def setup(profile, dest):
    symbol_delay.setup(profile, dest)
    cli = dest / "node_modules/typescript-language-server/lib/cli.mjs"
    cli.write_text(SOURCE)
    delay = dest / "delay.json"
    info = json.loads(delay.read_bytes())
    info.update(delay_ms=0, injected_version=-1, wrapper=sha(cli), script=sha(Path(__file__)))
    dump(dest / "fixture.json", info)
    delay.unlink()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("profile", type=Path)
    parser.add_argument("dest", type=Path)
    args = parser.parse_args()
    setup(args.profile, args.dest)
