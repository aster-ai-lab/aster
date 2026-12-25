// Only synthetic, pre-sanitized search results are supplied. Never opens a URL.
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
    let limit, ok = json::as_i64(json::member(record, "limit"));
    if !ok || limit < 1 || limit > 50 { exit(3); }
    let groups = json::member(record, "sources");
    guard groups else { exit(4); }
    var r = web::Ranking { .. };
    let constant, has_constant = json::as_f64(json::member(record, "constant"));
    let native, has_native = json::as_f64(json::member(record, "native"));
    if has_constant { r.tuning.rrf_rank_constant = constant; }
    if has_native { r.tuning.native_relevance_weight = native; }
    json::each(groups) { item =>
        let key, _ = json::as_string(json::member(item, "engine"));
        let source = web::source_index(key);
        if source < 0 { exit(5); }
        let weight, set = json::as_f64(json::member(item, "weight"));
        if set { r.tuning.weights[source] = weight; }
        web::merge_rows(r, source, json::member(item, "rows"));
    }
    var hits = web::Hits { limit: limit, plain: false, .. };
    let h = web::render_window(r, hits);
    print("{\"health\":[", h.usable, ",", h.hosts, ",", h.engines, ",", h.consensus, "],\"met\":",
          web::deficit(h, limit) == 0, ",\"items\":[", hits.body[..], "]}");
}

fn main() {
    var data: u8[>..] = [];
    read_stdin(data);
    for line in split(data[..], '\n') {
        if line.len != 0 { evaluate(line); }
    }
}
