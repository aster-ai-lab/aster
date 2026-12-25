import std;
import os;
import json;
import sync;
import aster_core;

fn main() {
    var root: u8[>..] = [];
    var path: u8[>..] = [];
    var tool: u8[>..] = [];
    var args: u8[>..] = [];
    arg(1, root);
    arg(2, path);
    arg(3, tool);
    arg(4, args);
    var real: u8[>..] = [];
    assert(realpath(root, real));
    var file: u8[>..] = [];
    if path.len > 0 { assert(tools::resolve(real, path, false, file)); }
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let parsed, err = json::parse(args, nodes, buf);
    assert(err.len == 0);
    let token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    var result: u8[>..] = [];
    let ok = intelligence::query(real, file, tool, parsed, token, result);
    print(result[..]);
    if !ok { exit(2); }
}
