import std;
import os;
import json;
import aster_json;
import aster_packages;
import aster_protocol;

fn check(line: const u8[:]) {
    var table: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let entry, err = json::parse(line, table, bytes);
    var cmd = protocol::Command { .. };
    let raw = value::encode(json::member(entry, "command"));
    if err.len > 0 || !protocol::decode(raw, cmd) { print("null"); return; }
    let hash = packages::sha256(protocol::encode(cmd.identity));
    print("{\"command_digest\":\"", cmd.digest[..], "\",\"identity_digest\":\"", hash[..], "\"}");
}

fn main() {
    var input: u8[>..] = [];
    read_stdin(input);
    for line in split(input[..], '\n') {
        if line.len > 0 { check(line); }
    }
}
