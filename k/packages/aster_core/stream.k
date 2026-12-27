// Incremental provider events. Each response owns its tool fragments until the
// terminal event. A broken stream cannot dispatch its partial tool calls.
namespace model;
import std;
import json;
import .turn;
import .value;
import .gemini;
import .anthropic;

struct Call {
    id: u8[..512] = "",
    name: u8[..128] = "",
    item: u8[..512] = "",
}

struct Fragment { index: i64, bytes: u8[] }

root struct Completion {
    text: u8[>..] = [],
    thought: u8[>..] = [],
    calls: Call[>..] = [],
    args: Fragment[>..] = [],
    arg_bytes: i64 = 0,
    terminal: bool = false,
    interrupted: bool = false,
    done: bool = false,
    limited: bool = false,
    refused: bool = false,
    invalid_name: bool = false,
    has_usage: bool = false,
    // Preserve raw counters across frames, independent of normalized totals.
    wire_input: i64 = -1,
    wire_output: i64 = -1,
    unmetered: bool = false,
    input: i64 = 0,
    output: i64 = 0,
    cached: i64 = 0,
    cache_written: i64 = 0,
    has_cache: bool = false,
    has_write: bool = false,
    gemini_provider: u8[..256] = "",
    gemini_model: u8[..256] = "",
    gemini_id: u8[>..] = [],
    gemini_finish: u8[..64] = "",
    gemini_parts: u8[>..] = [],
    gemini_bytes: i64 = 0,
}

fn reset_completion(reply: Completion&) {
    reply.text.clear();
    reply.thought.clear();
    reply.calls.clear();
    reply.args.clear();
    reply.arg_bytes = 0;
    reply.terminal = false;
    reply.interrupted = false;
    reply.done = false;
    reply.limited = false;
    reply.refused = false;
    reply.invalid_name = false;
    reply.has_usage = false;
    reply.wire_input = -1;
    reply.wire_output = -1;
    reply.unmetered = false;
    reply.input = 0;
    reply.output = 0;
    reply.cached = 0;
    reply.cache_written = 0;
    reply.has_cache = false;
    reply.has_write = false;
    reply.gemini_parts.clear();
    reply.gemini_id.clear();
    reply.gemini_finish.clear();
    reply.gemini_bytes = 0;
}

fn productive_bytes(reply: const Completion&) -> i64 {
    return reply.text.len + reply.thought.len + reply.arg_bytes + reply.calls.len;
}

fn arguments(reply: const Completion&, index: i64) -> u8[>..] {
    var out: u8[>..] = [];
    for f in reply.args {
        if f.index == index { out.append(f.bytes); }
    }
    if out.len == 0 { out.append("{}"); }
    return out;
}

fn fragment(reply: Completion&, index: i64, id: const u8[:], name: const u8[:], data: const u8[:], item: const u8[:]) -> bool {
    if !policy::valid_fragment(index, reply.args.len) || !policy::can_append(reply.arg_bytes, data.len, 8388608) { return false; }
    while reply.calls.len <= index { reply.calls.push(Call { .. }); }
    if reply.calls[index].id.len + id.len > 512 || item.len > 512 { return false; }
    reply.calls[index].id.append(id);
    if reply.calls[index].name.len + name.len > 128 { reply.invalid_name = true; }
    else { reply.calls[index].name.append(name); }
    if item.len > 0 {
        if reply.calls[index].item.len != 0 { return false; }
        reply.calls[index].item.append(item);
    }
    if data.len != 0 {
        reply.args.push(Fragment { index: index, bytes: data });
        reply.arg_bytes += data.len;
    }
    return true;
}

fn usage_field(field: json::Node?, previous: i64) -> i64 {
    guard field else { return previous; }
    match field.val { Null => { return -1; }, _ => {}, }
    let n, ok = json::as_i64(field);
    if !ok || n < 0 || !policy::cumulative_valid(previous, n) { return -2; }
    return n;
}

fn usage(reply: Completion&, totals: json::Node?, anthropic: bool = false) -> bool {
    guard totals else { return true; }
    match totals.val { Null => { return true; }, Obj => {}, _ => { return false; }, }
    var incoming = json::member(totals, "prompt_tokens");
    if !incoming { incoming .= json::member(totals, "input_tokens"); }
    var outgoing = json::member(totals, "completion_tokens");
    if !outgoing { outgoing .= json::member(totals, "output_tokens"); }
    let input = usage_field(incoming, reply.wire_input);
    let output = usage_field(outgoing, reply.wire_output);
    var details = json::member(totals, "prompt_tokens_details");
    if !details { details .= json::member(totals, "input_tokens_details"); }
    if details { match details.val { Null => {}, Obj => {}, _ => { return false; }, } }
    var read = json::member(details, "cached_tokens");
    if !read { read .= json::member(totals, "cache_read_input_tokens"); }
    if !read { read .= json::member(totals, "cached_tokens"); }
    if !read { read .= json::member(totals, "prompt_cache_hit_tokens"); }
    var written = json::member(details, "cache_write_tokens");
    if !written { written .= json::member(totals, "cache_creation_input_tokens"); }
    let hit = usage_field(read, if reply.has_cache { reply.cached } else { -1 });
    let write = usage_field(written, if reply.has_write { reply.cache_written } else { -1 });
    if input < -1 || output < -1 || hit < -1 || write < -1 { return false; }
    let total = if anthropic { policy::usage_total_separate(input, max(hit, 0), max(write, 0)) }
                else { policy::usage_total_inclusive(input, max(hit, 0), max(write, 0)) };
    if input >= 0 && total < 0 { return false; }
    // Commit atomically. A malformed late packet leaves the last snapshot intact.
    reply.wire_input = input;
    reply.wire_output = output;
    reply.input = max(total, 0);
    reply.output = max(output, 0);
    reply.cached = max(hit, 0);
    reply.cache_written = max(write, 0);
    reply.has_cache = hit >= 0;
    reply.has_write = write >= 0;
    reply.has_usage = input >= 0 && output >= 0;
    return true;
}

fn chunk(reply: Completion&, owner: i64, content: const u8[:], reasoning: bool) -> bool {
    if content.len == 0 { return true; }
    if reply.text.len + reply.thought.len + content.len > 16777216 { return false; }
    if reasoning { reply.thought.append(content); }
    else { reply.text.append(content); }
    if owner >= 0 {
        agent::post(agent::Event { owner: owner, kind: if reasoning { agent::THOUGHT } else { agent::TEXT }, data: content, .. });
    }
    return true;
}

fn responses_event(reply: Completion&, owner: i64, event: json::Node?, kind: const u8[:]) -> bool {
    if kind == "response.output_text.delta" { return chunk(reply, owner, value::text(event, "delta"), false); }
    if kind == "response.reasoning_summary_text.delta" { return chunk(reply, owner, value::text(event, "delta"), true); }
    if kind == "response.output_item.added" {
        let item = json::member(event, "item");
        if value::text(item, "type") != "function_call" { return true; }
        return fragment(reply, reply.calls.len, value::text(item, "call_id"), value::text(item, "name"), value::text(item, "arguments"), value::text(item, "id"));
    }
    if kind == "response.function_call_arguments.delta" {
        let id = value::text(event, "item_id");
        for c, i in reply.calls {
            if c.item[..] == id && id.len > 0 { return fragment(reply, i, "", "", value::text(event, "delta"), ""); }
        }
        return false;
    }
    if kind == "response.completed" || kind == "response.incomplete" {
        reply.terminal = true;
        reply.done = true;
        reply.limited = kind == "response.incomplete";
        return usage(reply, json::member(json::member(event, "response"), "usage"));
    }
    return kind != "response.failed" && kind != "response.error";
}

fn response_object(reply: Completion&, owner: i64, root: json::Node?) -> bool {
    let items = json::member(root, "output");
    guard items else { return false; }
    if value::text(root, "status") != "completed" || !value::is_array(items) { return false; }
    json::each(items) { item =>
        let kind = value::text(item, "type");
        if kind == "function_call" {
            if !fragment(reply, reply.calls.len, value::text(item, "call_id"), value::text(item, "name"),
                value::text(item, "arguments"), value::text(item, "id")) { return false; }
        }
        if kind == "message" {
            let body = json::member(item, "content");
            guard body else { return false; }
            json::each(body) { part =>
                if value::text(part, "type") == "refusal" { reply.refused = true; }
                if value::text(part, "type") == "output_text" && !chunk(reply, owner, value::text(part, "text"), false) { return false; }
            }
        }
    }
    reply.terminal = true;
    reply.done = true;
    return usage(reply, json::member(root, "usage"));
}

fn delta(reply: Completion&, owner: i64, payload: const u8[:]) -> bool {
    if reply.gemini_provider.len > 0 { return gemini_delta(reply, owner, payload); }
    if payload == "[DONE]" {
        reply.done = reply.terminal || (reply.calls.len == 0 && reply.text.len > 0);
        return reply.done;
    }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let event, err = json::parse(payload, doc, decoded);
    if err.len > 0 || !value::is_object(event) { return false; }
    let problem = json::member(event, "error");
    if problem {
        let code = value::text(problem, "code");
        reply.interrupted = code == "stream_failed" || code == "server_error" || code == "overloaded_error";
        return false;
    }
    let kind = value::text(event, "type");
    if value::text(event, "object") == "response" { return response_object(reply, owner, event); }
    if starts_with(kind, "response.") { return responses_event(reply, owner, event, kind); }
    if kind.len > 0 { return anthropic_event(reply, owner, event, kind); }
    let totals = json::member(event, "usage");
    if !usage(reply, totals) { return false; }
    let choices = json::member(event, "choices");
    guard choices else { return totals != null; }
    let first = choices.first;
    guard first else { return totals != null; }
    var change = json::member(first, "delta");
    if !change { change .= json::member(first, "message"); }
    if change {
        if !chunk(reply, owner, value::text(change, "reasoning_content"), true) { return false; }
        if !chunk(reply, owner, value::text(change, "content"), false) { return false; }
        let tools = json::member(change, "tool_calls");
        if tools {
            if !value::is_array(tools) { return false; }
            var index = 0;
            json::each(tools) { call =>
                let function = json::member(call, "function");
                if !fragment(reply, value::number(call, "index", index), value::text(call, "id"), value::text(function, "name"), value::text(function, "arguments"), "") { return false; }
                index++;
            }
        }
    }
    let reason = value::text(first, "finish_reason");
    if reason.len > 0 {
        reply.terminal = true;
        reply.limited = reason == "length" || reason == "max_tokens";
        reply.refused = reason == "content_filter";
        if reason != "stop" && reason != "tool_calls" && !reply.limited && !reply.refused { return false; }
    }
    return true;
}

// Parse the entire batch before deciding whether a bounded re-prompt is
// possible. A truncated stream or broken argument JSON is never retried here.
fn received(reply: Completion&) -> bool {
    for call in reply.calls { if call.name.len == 0 { reply.invalid_name = true; } }
    return valid_frame(reply, reply.invalid_name);
}

fn complete(reply: const Completion&) -> bool {
    return !reply.invalid_name && valid_frame(reply, false);
}

fn valid_frame(reply: const Completion&, allow_bad_name: bool) -> bool {
    if !reply.terminal && !reply.done { return false; }
    if reply.gemini_provider.len > 0 && (!reply.has_usage || reply.gemini_finish.len == 0) { return false; }
    if reply.calls.len > 0 && (reply.limited || reply.refused) { return false; }
    for call, i in reply.calls {
        if call.id.len == 0 || (call.name.len == 0 && !allow_bad_name) { return false; }
        for j in i { if reply.calls[j].id[..] == call.id[..] { return false; } }
        var doc: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let data = arguments(reply, i);
        let root, err = json::parse(data, doc, decoded);
        if err.len > 0 || !value::is_object(root) { return false; }
    }
    return true;
}

fn account(reply: const Completion&, totals: agent::Usage&) {
    totals.calls++;
    if !reply.has_usage {
        totals.incomplete = true;
        if !reply.unmetered { totals.output += (reply.text.len + reply.thought.len + 3) / 4; }
    } else {
        totals.input += reply.input;
        totals.output += reply.output;
        totals.cached += reply.cached;
        totals.cache_written += reply.cache_written;
        if reply.has_cache { totals.cache_reports++; }
        if reply.has_write { totals.write_reports++; }
    }
}
