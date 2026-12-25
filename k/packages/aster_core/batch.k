// Batch data flow. Planning and materialization are separate: no member of a
// step can observe data from a sibling even if the sibling finishes early.
namespace batches;
import std;
import json;
import text.unicode;
import .value;
import .policy;
import .permission_rules;
import .config;

struct Span { offset: i64 = 0, length: i64 = 0 }

struct Item {
    id: u8[..256] = "",
    name: u8[..128] = "",
    step: i64,
    input: Span = Span { .. },
    args: Span = Span { .. },
    result: Span = Span { .. },
    finished: bool = false,
    success: bool = false,
    exit_code: i64 = -1,
}

root struct Plan {
    entries: Item[>..] = [],
    inputs: u8[>..] = [],
    arguments: u8[>..] = [],
    output: u8[>..] = [],
    bindings: u8[>..] = [],
    concurrency: i64 = 8,
    highest: i64 = 0,
    successes: i64 = 0,
}

fn put(bytes: u8[>..]&, text: const u8[:]) -> Span {
    let s = Span { offset: bytes.len, length: text.len };
    bytes.append(text);
    return s;
}

fn get(bytes: const u8[:], span: Span) -> const u8[:] {
    return bytes[span.offset..span.offset + span.length];
}

fn prepare(args: json::Node?, plan: Plan&) -> bool {
    let calls = json::member(args, "invocations");
    guard calls else { return false; }
    if !value::is_array(calls) { return false; }
    if json::member(args, "max_concurrency") {
        plan.concurrency = min(16, value::number(args, "max_concurrency"));
        if plan.concurrency < 1 { return false; }
    }
    json::each(calls) { call =>
        let name = value::text(call, "tool");
        let id = value::text(call, "id");
        let step = if json::member(call, "step") { value::number(call, "step") } else { 1 };
        let input = json::member(call, "args");
        if plan.entries.len >= 32 || name.len == 0 || name.len > 128 || !config::clean(name) ||
            permissions::lowercase(trim(name))[..] == "batch" || trim(name) != name || step < 1 || step > 32 ||
            !value::is_object(input) || (json::member(call, "id") && (trim(id).len == 0 || id.len > 256 || !config::clean(id))) {
            return false;
        }
        if id.len > 0 {
            for previous in plan.entries { if previous.id[..] == id { return false; } }
        }
        var item = Item { step: step, .. };
        item.name.append(name);
        item.id.append(id);
        item.input = put(plan.inputs, value::encode(input));
        plan.entries.push(item);
        plan.highest = max(plan.highest, step);
    }
    return plan.entries.len > 0;
}

fn lookup(bindings: json::Node?, key: const u8[:], out: u8[>..]&) -> bool {
    if key.len == 0 || key.len > 4096 { return false; }
    var item = bindings;
    for part in split(key, '.') {
        if part.len == 0 { return false; }
        guard item else { return false; }
        if value::is_array(item) {
            for c in part { if !ascii::is_digit(c) { return false; } }
            let index, ok = parse_int(part);
            if !ok || index < 0 { return false; }
            var elem = item.first;
            var i = 0;
            while elem && i < index { elem .= elem.next; i++; }
            item .= elem;
        } else { item .= json::member(item, part); }
    }
    guard item else { return false; }
    let start = out.len;
    value::write(out, item);
    return out.len - start <= 16384;
}

recursive fn materialize(node: json::Node?, previous: json::Node?, out: u8[>..]&, depth: i64 = 0) -> bool {
    guard node else { return false; }
    if depth > 64 || out.len > 1048576 { return false; }
    let object = value::is_object(node);
    if object || value::is_array(node) {
        if object && json::member(node, "$ref") {
            let first = node.first;
            guard first else { return false; }
            return !first.next && lookup(previous, value::text(node, "$ref"), out);
        }
        out.push(if object { '{' } else { '[' });
        var element = node.first;
        while element {
            if object { json::format_key(out, element.key); }
            if !materialize(element, previous, out, depth + 1) { return false; }
            element .= element.next;
            if element { out.push(','); }
        }
        out.push(if object { '}' } else { ']' });
    } else { value::write(out, node); }
    return out.len <= 1048576;
}

fn complete(plan: Plan&, index: i64, ok: bool, code: i64, response: const u8[:]) {
    let item: Item& = plan.entries[index];
    if item.finished { return; }
    item.finished = true;
    item.success = ok;
    item.exit_code = if code >= 0 { code } else if ok { 0 } else { 1 };
    item.result = put(plan.output, unicode::truncate_utf8(response, 1048576));
    if ok { plan.successes++; }
}

fn resolve_step(plan: Plan&, step: i64) -> i64 {
    let encoded = str("{", plan.bindings[..], "}");
    var previous: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, problem = json::parse(encoded, previous, decoded);
    if problem.len != 0 { return -1; }
    var size = 0;
    for i in plan.entries.len {
        if plan.entries[i].step != step { continue; }
        var nodes: json::Node[>..] = [];
        var text: u8[>..] = [];
        let args, error = json::parse(get(plan.inputs, plan.entries[i].input), nodes, text);
        var raw: u8[>..] = [];
        if error.len != 0 || !materialize(args, root, raw) || raw.len < 2 || raw[0] != '{' {
            complete(plan, i, false, 1, "Invalid or unavailable $ref. Use a value from a successful earlier step.");
        } else {
            plan.entries[i].args = put(plan.arguments, raw);
            size++;
        }
    }
    return size;
}

fn bind_step(plan: Plan&, step: i64) {
    for item in plan.entries {
        if item.id.len == 0 || item.step != step || !item.success || item.result.length > 16384 { continue; }
        let text = get(plan.output, item.result);
        var nodes: json::Node[>..] = [];
        var bytes: u8[>..] = [];
        let doc, problem = json::parse(text, nodes, bytes);
        var binding = str("{\"tool\":", value::quoted(item.name)[..], ",\"exit_code\":", item.exit_code, ",\"output\":");
        if problem.len == 0 { value::write(binding, doc); } else { json::format_string(binding, text); }
        binding.append(",\"output_lines\":[");
        var pos = 0;
        while pos < text.len {
            let n = find(text[pos..], "\n");
            let end = if n < 0 { text.len } else { pos + n };
            if pos > 0 { binding.push(','); }
            json::format_string(binding, text[pos..if end > pos && text[end - 1] == '\r' { end - 1 } else { end }]);
            pos = end + 1;
        }
        binding.append("],\"metadata\":");
        if problem.len == 0 && value::is_object(doc) { value::write(binding, doc); }
        else { binding.append("null"); }
        binding.push('}');
        if binding.len > 16384 { continue; }
        if plan.bindings.len > 0 { plan.bindings.push(','); }
        json::format_key(plan.bindings, item.id);
        plan.bindings.append(binding[..]);
    }
}

fn render(plan: const Plan&, out: u8[>..]&) -> bool {
    var failed = str("[");
    for item, i in plan.entries {
        format(out, "--- [", i + 1, " / step ", item.step, ": ", item.name[..]);
        if item.id.len > 0 { format(out, " · ", item.id[..]); }
        out.append("] ---\n");
        if !item.success {
            if failed.len > 1 { failed.append(", "); }
            format(failed, i);
            out.append("ERROR: ");
        }
        if !item.finished { out.append("Skipped"); }
        else {
            let result = get(plan.output, item.result);
            let bound = unicode::truncate_utf8(result, max(256, 1048576 / plan.entries.len - 512));
            out.append(bound);
            if bound.len != result.len { out.append("\n[truncated]"); }
        }
        out.push('\n');
    }
    if plan.successes > 0 && plan.successes != plan.entries.len {
        format(out, "\nBatch completed with ", plan.successes, " successful and ", plan.entries.len - plan.successes,
            " failed item(s). Retry only failed indices ", failed[..], "]; do not repeat successful items.\n");
    }
    return plan.successes > 0;
}
