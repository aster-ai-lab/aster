import std;
import os;
import aster_os;
import aster_core;

fn main() {
    var p = duplex::Endpoint { .. };
    let command = "/bin/cat\0\0";
    let start = duplex::create(p, command, "/tmp", process::environment());
    print("spawn ", start);
    if !start { exit(1); }
    defer duplex::close(p);
    for i in 2 {
        let data = str("fragment ", i, "\n");
        assert(duplex::push(p, data, 200) == data.len);
        var out: u8[>..] = [];
        assert(duplex::pull(p, out, 1000) == data.len);
        assert(data[..] == out[..]);
    }
}
