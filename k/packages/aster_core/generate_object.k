// A schema-constrained request runs with the parent's selected provider and
// usage counters and has neither a tool catalog nor an approval channel.
namespace object_tool;
import std;
import sync;
import json;
import text.unicode;
import aster_schema;
import .turn;
import .transport;
import .config;
import .value;

fn depth_ok(raw: const u8[:]) -> bool {
    var depth = 0;
    var quoted = false;
    var escaped = false;
    for c in raw {
        if escaped { escaped = false; continue; }
        if quoted && c == '\\' { escaped = true; continue; }
        if c == '"' { quoted = !quoted; continue; }
        if !quoted && (c == '{' || c == '[') {
            depth++;
            if depth > 32 { return false; }
        }
        if !quoted && (c == '}' || c == ']') { depth--; }
    }
    return !quoted && depth == 0;
}

fn valid(args: json::Node?, document: const u8[:]) -> bool {
    if !value::fields(args, " schema schema_name schema_description prompt system mode max_repair_attempts include_raw_text timeout_ms ") ||
        document.len > 65536 || !depth_ok(document) || !schema::supported(document) { return false; }
    let prompt = value::text(args, "prompt");
    let mode = value::text(args, "mode");
    let name = value::text(args, "schema_name");
    if trim(prompt).len == 0 || prompt.len > 131072 || name.len > 59 ||
        value::text(args, "system").len > 32768 || value::text(args, "schema_description").len > 4096 { return false; }
    for key in ["mode", "schema_name", "system", "schema_description"] {
        let field = json::member(args, key);
        if field {
            let _, ok = json::as_string(field);
            if !ok { return false; }
        }
    }
    if name.len == 0 && json::member(args, "schema_name") { return false; }
    for c in name { if !ascii::is_alnum(c) && c != '_' && c != '-' { return false; } }
    if json::member(args, "mode") && mode != "strict" && mode != "auto" && mode != "json" && mode != "prompt" && mode != "tool" { return false; }
    if json::member(args, "include_raw_text") {
        let _, ok = json::as_bool(json::member(args, "include_raw_text"));
        if !ok { return false; }
    }
    if json::member(args, "timeout_ms") {
        let n = value::number(args, "timeout_ms", -1);
        if n < 1000 || n > 600000 { return false; }
    }
    if json::member(args, "max_repair_attempts") {
        let n = value::number(args, "max_repair_attempts", -1);
        if n < 0 || n > 5 { return false; }
    }
    return true;
}

thread_fn limit(parent: sync::CancelToken, child: sync::CancelToken, milliseconds: i64) {
    let deadline = clock_ns() + milliseconds * 1000000;
    loop {
        let remaining = (deadline - clock_ns()) / 1000000;
        if remaining <= 0 || sync::cancel_token_is_canceled(parent) {
            sync::cancel_token_cancel(child);
            return;
        }
        if sync::cancel_token_wait_done(child, min(remaining, 20)) { return; }
    }
}

fn invoke(run: const agent::Run&, args: json::Node?, totals: agent::Usage&, out: u8[>..]&) -> bool {
    let document = value::encode(json::member(args, "schema"));
    if !valid(args, document) { out.append("Invalid generate_object request or schema."); return false; }
    if sync::cancel_token_is_canceled(run.cancel) { return false; }
    let timer = sync::cancel_token_new();
    let monitor = thread_spawn(limit, run.cancel, timer, value::number(args, "timeout_ms", 120000));
    defer {
        sync::cancel_token_mark_done(timer);
        thread_wait(monitor);
        sync::cancel_token_release(timer);
    }
    // As with providers without native constrained decoding, use the schema
    // in the prompt and validate locally, including after a repair attempt.
    let instruction = str(value::text(args, "system"), "\nReturn exactly one JSON value, with no markdown or commentary. Do not call tools.\n",
        value::text(args, "schema_name"), " ", value::text(args, "schema_description"), "\nJSON Schema:\n", document[..]);
    var request = str("{\"role\":\"user\",\"content\":", value::quoted(value::text(args, "prompt"))[..], "}");
    let repairs = value::number(args, "max_repair_attempts", 2);
    let old = totals;
    // Messages API auxiliary completions return one complete content array.
    let streaming = config::protocol_of(config::connection(run.provider, run.model)) != "anthropic";
    for attempt in 0..repairs + 1 {
        var reply = model::Completion { .. };
        var error: u8[>..] = [];
        let valid_reply = model::infer(run, request, reply, totals, false, timer, error, false, instruction, false, streaming);
        if sync::cancel_token_is_canceled(run.cancel) || sync::cancel_token_is_canceled(timer) {
            out.append("Object generation was cancelled or timed out.");
            return false;
        }
        if !valid_reply || reply.limited || reply.refused || reply.invalid_name || reply.calls.len != 0 {
            out.append("Unable to obtain a structured response from the selected model.");
            return false;
        }
        var object: u8[>..] = [];
        if schema::extract(document, reply.text, object) {
            let input = totals.input - old.input;
            let output = totals.output - old.output;
            format(out, "{\"object\":", object[..], ",\"repair_rounds\":", attempt, ",\"mode_used\":\"prompt\",\"usage\":{\"prompt_tokens\":",
                input, ",\"completion_tokens\":", output, ",\"total_tokens\":", input + output,
                ",\"cache_read_tokens\":", totals.cached - old.cached, ",\"cache_write_tokens\":", totals.cache_written - old.cache_written, "}");
            if value::flag(args, "include_raw_text") { format(out, ",\"raw_text\":", value::quoted(reply.text)[..]); }
            out.push('}');
            return true;
        }
        if attempt < repairs {
            format(request, ",{\"role\":\"assistant\",\"content\":", value::quoted(unicode::truncate_utf8(reply.text, 8192))[..],
                "},{\"role\":\"user\",\"content\":\"The previous response failed local schema validation. Correct it. Return exactly one matching JSON value.\"}");
        }
    }
    out.append("No generated value satisfied the requested JSON Schema.");
    return false;
}
