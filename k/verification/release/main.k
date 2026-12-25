import std;
import os;
import json;
import aster_json;
import aster_release;

fn output(doc: const release::Manifest&) {
    print("{\"identity\":", value::quoted(doc.identity)[..], ",\"canonical\":", value::quoted(doc.canonical)[..],
        ",\"verified\":", release::verify(doc), "}");
}

fn exercise(line: const u8[:]) -> bool {
    var nodes: json::Node[>..] = [];
    var text: u8[>..] = [];
    let request, err = json::parse(line, nodes, text);
    var doc = release::Manifest { .. };
    if err.len > 0 || !release::admit(value::text(request, "source"), doc) { return false; }
    let binding = json::member(request, "bind");
    if !binding { output(doc); return true; }
    var refs: release::Reference[>..] = [];
    let list = json::member(binding, "references");
    guard list else { return false; }
    if !value::is_array(list) { return false; }
    json::each(list) { item =>
        let kind = value::text(item, "kind");
        let uri = value::text(item, "uri");
        let digest = value::text(item, "digest");
        if kind.len > 128 || uri.len > 2048 || digest.len > 71 || refs.len >= 256 { return false; }
        refs.push(release::Reference { kind: kind, uri: uri, digest: digest });
    }
    var bound = release::Manifest { .. };
    if !release::bind_publication(doc, value::text(binding, "artifact"), refs, bound) { return false; }
    output(bound);
    return true;
}

fn main() {
    var input: u8[>..] = [];
    read_stdin(input);
    for line in split(input[..], '\n') {
        if line.len > 0 && !exercise(line) { print("null"); }
    }
}
