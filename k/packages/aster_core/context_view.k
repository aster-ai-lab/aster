// A read-only projection of the session facts. Keep offsets and fingerprints
// for grouping, never a second copy of the result log or a monetary estimate.
namespace contextview;
import std;
import json;
import crypto;
import .turn;
import .value;
import .store;

struct Call {
    offset: i64,
    id: i64,
    args: i64,
    end: i64,
}

struct Weight {
    key: u8[..64] = "",
    start: i64,
    end: i64,
    bytes: i64,
}

root struct Results {
    pending: Call[>..] = [],
    index: i64 = 0,
    fields: u8[>..] = [],
    labels: u8[>..] = [],
    weights: Weight[>..] = [],
    total: i64 = 0,
}

fn remember(results: Results&, node: json::Node?) -> bool {
    let name = value::text(node, "name");
    let id = value::text(node, "id");
    let args = json::member(node, "args");
    if name.len == 0 || name.len > 512 || id.len > 4096 || !args || results.pending.len >= 1024 { return false; }
    let start = results.fields.len;
    results.fields.append(name);
    results.fields.append(id);
    value::write(results.fields, args);
    results.pending.push(Call { offset: start, id: start + name.len, args: start + name.len + id.len, end: results.fields.len });
    return true;
}

fn weigh(results: Results&, text: const u8[:]) -> bool {
    if results.weights.len >= 262144 { return false; }
    var call = Call { .. };
    if results.index < results.pending.len {
        call = results.pending[results.index];
        results.index++;
    }
    let name = results.fields[call.offset..call.id];
    let id = results.fields[call.id..call.args];
    let args = results.fields[call.args..call.end];
    let note = str("\n\n[aster host: `", name, "` returned byte-identical output for identical arguments");
    let cut = rfind(text, note[..]);
    let observed = if cut >= 0 { text[..cut] } else { text };
    var key: u8[>..] = [];
    crypto::sha256_hex(str(name, "\n", args, "\n", observed), key);
    let start = results.labels.len;
    format(results.labels, name, " (", id, ")");
    var item = Weight { start: start, end: results.labels.len, bytes: text.len, .. };
    item.key.append(key[..]);
    results.weights.push(item);
    results.total += text.len;
    return true;
}

fn record(results: Results&, fact: json::Node?) -> bool {
    let kind = value::text(fact, "type");
    let data = json::member(fact, "payload");
    if kind.len == 0 || !data { return false; }
    if kind == "model.turn" && value::text(data, "kind") == "tool" {
        results.pending.clear();
        results.index = 0;
        results.fields.clear();
        if !remember(results, json::member(data, "call")) { return false; }
        let also = json::member(data, "also");
        if also {
            if !value::is_array(also) { return false; }
            json::each(also) { item => if !remember(results, item) { return false; } }
        }
    }
    if kind != "tool.result" { return true; }
    let receipt = json::member(data, "receipt");
    let raw = if receipt { value::text(receipt, "output") } else { value::text(data, "output") };
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let envelope, err = json::parse(raw, nodes, bytes);
    if err.len == 0 && value::text(envelope, "kind") == "aster.fact_tool_result" {
        let text, ok = json::as_string(json::member(envelope, "text"));
        if ok { return weigh(results, text); }
    }
    return weigh(results, raw);
}

fn collect(results: Results&, raw: const u8[:]) -> bool {
    if raw.len > store::MAX_HISTORY { return false; }
    var start = 0;
    for c, i in raw {
        if c != '\n' { continue; }
        if i <= start || i - start > 16777216 { return false; }
        var nodes: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let fact, err = json::parse(raw[start..i], nodes, strings);
        if err.len > 0 || !record(results, fact) { return false; }
        start = i + 1;
    }
    return start == raw.len;
}

fn render(results: const Results&, out: u8[>..]&) {
    var order: i64[>..] = [];
    for _, i in results.weights { order.push(i); }
    // The first occurrence owns the original size. Later identical outputs
    // can have a different length because of the appended repetition note.
    sort(order[..]) { a,b =>
        compare(results.weights[a].key[..], results.weights[b].key[..]) < 0 ||
        (results.weights[a].key[..] == results.weights[b].key[..] && a < b)
    }
    var repeats = 0;
    var bytes = 0;
    for id, i in order {
        if i > 0 && results.weights[id].key[..] == results.weights[order[i-1]].key[..] {
            repeats++;
            bytes += results.weights[id].bytes;
        }
    }
    format(out, "\nResults: ", order.len, " tool results, ", results.total, " bytes; ", repeats, " repeated (", bytes, " bytes)");
    sort(order[..]) { a,b =>
        results.weights[a].bytes > results.weights[b].bytes ||
        (results.weights[a].bytes == results.weights[b].bytes && a < b)
    }
    for i in min(5, order.len) {
        let entry = results.weights[order[i]];
        let size = str(entry.bytes);
        format(out, "\n  ", "         "[..max(0, 9-size.len)], size[..], " B  ", results.labels[entry.start..entry.end]);
    }
}

fn cost(dir: const u8[:], id: const u8[:], prefix: const u8[:], model: const u8[:], usage: const agent::Usage&) -> u8[>..] {
    var out = str("Session: ", prefix, "\nModel:   ", model,
        "\nTokens:  ", usage.input, " prompt, ", usage.output, " completion, ", usage.input + usage.output, " total\nCache:   ");
    if usage.cache_reports > 0 && usage.input > 0 && usage.cached <= usage.input && usage.input <= 1000000000000000 {
        let n = usage.cached * 1000;
        var tenth = n / usage.input;
        let twice = (n % usage.input) * 2;
        if twice > usage.input || (twice == usage.input && tenth % 2 == 1) { tenth++; }
        format(out, usage.cached, " read (", tenth / 10, ".", tenth % 10, "% of prompt), ", usage.cache_written, " written");
    } else { out.append("not reported by the provider"); }
    var raw: u8[>..] = [];
    var results = Results { .. };
    if !store::read_bounded(config::join_path(dir, str(id, ".jsonl")), store::MAX_HISTORY, raw) || !collect(results, raw) {
        out.append("\nResults: unavailable");
    } else { render(results, out); }
    return out;
}
