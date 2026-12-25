import std;
import os;
import json;
import aster_core;
import aster_web;

fn evaluate(line: const u8[:]) {
    var nodes: json::Node[>..] = [];
    var text: u8[>..] = [];
    let record, err = json::parse(line, nodes, text);
    if err.len > 0 { exit(2); }
    let engine, ok = json::as_string(json::member(record, "engine"));
    let html, valid = json::as_string(json::member(record, "html"));
    if !ok || !valid { exit(3); }
    var hits = web::Hits { limit: 1, plain: false, .. };
    var blocked = false;
    let parsed = web::checked_html(engine, html, hits, blocked);
    if blocked && (parsed || hits.count != 0 || hits.body.len != 0) { exit(4); }
    print(blocked);
}

fn main() {
    var data: u8[>..] = [];
    read_stdin(data);
    for line in split(data[..], '\n') {
        if line.len > 0 { evaluate(line); }
    }
}
