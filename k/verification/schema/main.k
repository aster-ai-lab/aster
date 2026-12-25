import std;
import os;
import json;
import aster_schema;

fn check(line: const u8[:]) {
    var nodes: json::Node[>..] = [];
    var text: u8[>..] = [];
    let record, err = json::parse(line, nodes, text);
    let rule = json::member(record, "schema");
    if err.len > 0 { print("parse"); }
    else if !schema::valid_schema(rule) { print("schema"); }
    else { print(schema::accepts(rule, json::member(record, "data"))); }
}

fn main() {
    var input: u8[>..] = [];
    read_stdin(input);
    for line in split(input[..], '\n') {
        if line.len > 0 { check(line); }
    }
}
