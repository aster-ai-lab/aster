// Verification-only adapter. One JSON string per line, raw f32 LE rows out.
import aster_embedding;
import std;
import json;
import binary;
import os;

fn main() {
    var model = embedding::Model { .. };
    var err: u8[>..] = [];
    if !embedding::load(model, err) { write_stderr(err); exit(1); }
    var input: u8[>..] = [];
    var result: u8[>..] = [];
    read_stdin(input);
    each_split(input, '\n') { line =>
        if line.len > 0 {
            var doc: json::Node[>..] = [];
            var decoded: u8[>..] = [];
            let node, error = json::parse(line, doc, decoded);
            let s, ok = json::as_string(node);
            var vec: f32[256] = [0.0; 256];
            if error.len > 0 || !ok || !embedding::encode(model, s, vec[..]) { exit(2); }
            for v in vec { binary::write_f32le(result, v); }
        }
    }
    write_stdout(result);
}
