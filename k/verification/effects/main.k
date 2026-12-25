import aster_core;
import std;
import os;
import path;

fn main() {
    var dir: u8[>..] = [];
    arg(1, dir); if !is_dir(dir) { exit(1); }
    var log = effects::Journal { .. };
    let code = effects::open(log, dir, path::base(dir));
    defer effects::close(log);
    if code.len != 0 { print(code, " ", log.seq); exit(2); }
    print("{\"bytes\":", log.bytes, ",\"seq\":", log.seq, ",\"turn\":", log.turn,
          ",\"digest\":\"", effects::cut(log.state)[..], "\",\"pending\":", effects::unresolved(log)[..], "}");
}
