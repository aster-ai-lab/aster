// GenerateContent binds calls to their native ids, including the absence of an
// id. Thought signatures are carried only to the originating provider/model.
namespace model;
import std;
import json;
import url;
import http.client;
import .value;
import .config;
import .turn;
import .stream;
import .gemini;
import .catalog;
import .images;

struct GeminiPending {
    id: u8[..512] = "",
    name: u8[..128] = "",
    native: bool,
    matched: bool = false,
}

fn gemini_url(req: http::Request&, base: const u8[:], id: const u8[:], streaming: bool, catalog: bool = false) -> bool {
    if id.len == 0 || id.len > 256 || !config::clean(id) || trim(id).len != id.len ||
        find(base, "#") >= 0 || !config::clean(base) { return false; }
    let endpoint = if base.len > 0 { base } else { "https://generativelanguage.googleapis.com" };
    let path, query, params = split_once(endpoint, '?');
    let _, address, scheme = split_once(path, ':');
    if !scheme || !starts_with(address, "//") { return false; }
    let authority, _, _ = split_once(address[2..], '/');
    if authority.len == 0 || find(authority, "@") >= 0 { return false; }
    var result = str(path);
    while result.len > 0 && result[result.len - 1] == '/' { result.pop(); }
    if !ends_with(result[..], "/models") {
        if !ends_with(result[..], "/v1") && !ends_with(result[..], "/v1beta") { result.append("/v1beta"); }
        result.append("/models");
    }
    result.push('/');
    url::percent_encode(id, result);
    if !catalog { result.append(if streaming { ":streamGenerateContent" } else { ":generateContent" }); }
    var first = true;
    if params {
        for pair in split(query, '&') {
            if pair.len == 0 { continue; }
            let name, _, _ = split_once(pair, '=');
            var decoded: u8[>..] = [];
            if !url::percent_decode_query(name, decoded) { return false; }
            if decoded[..] == "key" { return false; }
            if decoded[..] == "alt" { continue; }
            result.push(if first { '?' } else { '&' });
            result.append(pair);
            first = false;
        }
    }
    if streaming { result.append(if first { "?alt=sse" } else { "&alt=sse" }); }
    if result.len > req.url.cap { return false; }
    req.url.append(result[..]);
    return true;
}

fn gemini_state(history: u8[>..]&, reply: const Completion&) {
    if reply.gemini_parts.len == 0 { return; }
    format(history, ",\"_aster_gemini\":{\"provider\":", value::quoted(reply.gemini_provider)[..],
        ",\"model\":", value::quoted(reply.gemini_model)[..], ",\"parts\":[", reply.gemini_parts[..], "],\"call_ids\":[");
    for call, i in reply.calls {
        if i > 0 { history.push(','); }
        json::format_string(history, call.id);
    }
    history.append("]}");
}

fn gemini_append(parts: u8[>..]&, part: const u8[:]) {
    if parts.len > 0 { parts.push(','); }
    parts.append(part);
}

fn gemini_resolve(parts: u8[>..]&, message: json::Node?, pending: GeminiPending[>..]&) -> bool {
    let id = value::text(message, "tool_call_id");
    let text, valid = json::as_string(json::member(message, "content"));
    if !valid || id.len == 0 { return false; }
    for item, i in pending {
        if id == item.id[..] && !item.matched {
            let prefix, _, _ = split_once(text, '\n');
            let failed = (starts_with(prefix, "Tool exit code: ") && prefix != "Tool exit code: 0") ||
                value::flag(message, "is_error");
            var body = str("{\"functionResponse\":{\"name\":", value::quoted(item.name)[..]);
            if item.native { format(body, ",\"id\":", value::quoted(item.id)[..]); }
            format(body, ",\"response\":{\"", if failed { "error" } else { "output" }, "\":", value::quoted(text)[..], "}}}");
            gemini_append(parts, body);
            pending[i].matched = true;
            return true;
        }
    }
    return false;
}

fn gemini_content(parts: u8[>..]&, content: json::Node?, text_only: bool) -> bool {
    guard content else { return false; }
    if !value::is_array(content) {
        let text, valid = json::as_string(content);
        if !valid { return value::encode(content)[..] == "null"; }
        if text.len > 0 { gemini_append(parts, str("{\"text\":", value::quoted(text)[..], "}")); }
        return true;
    }
    json::each(content) { item =>
        let kind = value::text(item, "type");
        if kind == "text" {
            let text, valid = json::as_string(json::member(item, "text"));
            if !valid { return false; }
            gemini_append(parts, str("{\"text\":", value::quoted(text)[..], "}"));
        } else if kind == "image_url" && !text_only {
            var bytes: u8[>..] = [];
            let mime = images::parse_image(item, bytes);
            if mime.len == 0 || images::kind(bytes) != mime { return false; }
            let _, pixels, _ = split_once(value::text(json::member(item, "image_url"), "url"), ',');
            gemini_append(parts, str("{\"inlineData\":{\"mimeType\":", value::quoted(mime)[..], ",\"data\":", value::quoted(pixels)[..], "}}"));
        } else { return false; }
    }
    return true;
}

fn gemini_message(parts: u8[>..]&, message: json::Node?, origin: const u8[:], run: const agent::Run&, pending: GeminiPending[>..]&) -> bool {
    let role = value::text(message, "role");
    let calls = json::member(message, "tool_calls");
    let saved = json::member(message, "_aster_gemini");
    if role == "tool" { return !saved && !calls && gemini_resolve(parts, message, pending); }
    if role != "user" && role != "assistant" { return false; }
    if (saved || calls) && role != "assistant" { return false; }
    for item in pending { if !item.matched { return false; } }
    pending.clear();
    var projected = Completion { .. };
    var ids: u8[..512][>..] = [];
    if saved {
        let wire = json::member(saved, "parts");
        let names = json::member(saved, "call_ids");
        guard wire else { return false; }
        guard names else { return false; }
        if !value::is_array(wire) || !wire.first || !value::is_array(names) { return false; }
        json::each(wire) { part =>
            if run.model.text_only && (json::member(part, "inlineData") || json::member(part, "inline_data")) { return false; }
            if !gemini_part(projected, -1, part) { return false; }
        }
        json::each(names) { name =>
            let id, valid = json::as_string(name);
            var entry: u8[..512] = "";
            if !valid || id.len == 0 || id.len > entry.cap || ids.len >= 1024 { return false; }
            entry.append(id);
            ids.push(entry);
        }
        if !policy::replay_native(value::text(saved, "provider") == origin, value::text(saved, "model") == run.model.id[..],
            projected.text[..] == value::text(message, "content"), projected.gemini_parts.len, ids.len, projected.calls.len) { return false; }
        parts.append(projected.gemini_parts[..]);
    } else if !gemini_content(parts, json::member(message, "content"), run.model.text_only) { return false; }
    if calls {
        if !value::is_array(calls) { return false; }
        json::each(calls) { call =>
            let fnc = json::member(call, "function");
            let id = value::text(call, "id");
            let name = value::text(fnc, "name");
            if id.len == 0 || name.len == 0 || id.len > 512 || name.len > 128 || !config::clean(id) || !config::clean(name) || pending.len >= 1024 { return false; }
            for prior in pending { if id == prior.id[..] { return false; } }
            var args: json::Node[>..] = [];
            var bytes: u8[>..] = [];
            let input, err = json::parse(value::text(fnc, "arguments"), args, bytes);
            if err.len > 0 || !value::is_object(input) { return false; }
            var native = true;
            if saved {
                let i = pending.len;
                if i >= projected.calls.len || id != ids[i][..] || name != projected.calls[i].name[..] ||
                    arguments(projected, i)[..] != value::encode(input)[..] { return false; }
                native = projected.calls[i].item.len > 0;
                if native && id != projected.calls[i].id[..] { return false; }
            } else {
                gemini_append(parts, str("{\"functionCall\":{\"id\":", value::quoted(id)[..], ",\"name\":", value::quoted(name)[..],
                    ",\"args\":", value::encode(input)[..], "}}"));
            }
            var waiting = GeminiPending { native: native, .. };
            waiting.name.append(name);
            waiting.id.append(id);
            pending.push(waiting);
        }
    }
    return parts.len > 0 && (!saved || pending.len == projected.calls.len);
}

fn gemini_contents(out: u8[>..]&, history: const u8[:], run: const agent::Run&) -> bool {
    let origin = gemini_origin(run);
    if origin.len == 0 || history.len > 67108864 { return false; }
    let raw = str("[", history, "]");
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let list, err = json::parse(raw, nodes, bytes);
    guard list else { return false; }
    if err.len > 0 || !value::is_array(list) { return false; }
    var pending: GeminiPending[>..] = [];
    var first = true;
    var assistant = false;
    json::each(list) { message =>
        var parts: u8[>..] = [];
        if !gemini_message(parts, message, origin, run, pending) { return false; }
        let model_role = value::text(message, "role") == "assistant";
        if first || model_role != assistant {
            if !first { out.append("]},"); }
            format(out, "{\"role\":\"", if model_role { "model" } else { "user" }, "\",\"parts\":[");
            assistant = model_role;
            first = false;
        } else { out.push(','); }
        out.append(parts[..]);
        if out.len > GEMINI_BYTES { return false; }
    }
    for item in pending { if !item.matched { return false; } }
    if first { return false; }
    out.append("]}");
    return true;
}

fn gemini_declarations(out: u8[>..]&, run: const agent::Run&, child: bool, host: const tools::HostFeatures&) -> bool {
    let raw = str("[", tools::schemas(false, child, run.mode, run.remote, host)[..], "]");
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let list, issue = json::parse(raw, nodes, decoded);
    guard list else { return false; }
    if issue.len > 0 || !value::is_array(list) { return false; }
    if !list.first { return true; }
    out.append(",\"tools\":[{\"functionDeclarations\":[");
    var first = true;
    json::each(list) { entry =>
        let f = json::member(entry, "function");
        let parameters = json::member(f, "parameters");
        if value::text(f, "name").len == 0 || !value::is_object(parameters) { return false; }
        if !first { out.push(','); }
        first = false;
        format(out, "{\"name\":", value::quoted(value::text(f, "name"))[..],
            ",\"description\":", value::quoted(value::text(f, "description"))[..], ",\"parametersJsonSchema\":");
        value::write(out, parameters);
        out.push('}');
    }
    out.append("]}]");
    return true;
}

fn gemini_body(out: u8[>..]&, run: const agent::Run&, history: const u8[:], system: const u8[:], child: bool,
        with_tools: bool, host: const tools::HostFeatures&, schema: const u8[:]) -> bool {
    let max_output = if run.model.max_output > 0 { run.model.max_output } else { 8192 };
    out.append("{\"contents\":[");
    if !gemini_contents(out, history, run) { return false; }
    format(out, "],\"systemInstruction\":{\"parts\":[{\"text\":", value::quoted(system)[..],
        "}]},\"generationConfig\":{\"candidateCount\":1,\"maxOutputTokens\":", max_output);
    if config::supports(run.model.control, run.effort) {
        if run.model.control.mode[..] == "budget" {
            let budget = config::effort_budget(run.effort);
            format(out, ",\"thinkingConfig\":{\"thinkingBudget\":", budget, ",\"includeThoughts\":", budget > 0, "}");
        } else if run.effort[..] == "none" {
            out.append(",\"thinkingConfig\":{\"thinkingBudget\":0}");
        } else {
            let level = str(run.effort[..]);
            to_upper(level[..]);
            if level[..] != "MINIMAL" && level[..] != "LOW" && level[..] != "MEDIUM" && level[..] != "HIGH" { return false; }
            format(out, ",\"thinkingConfig\":{\"thinkingLevel\":", value::quoted(level)[..], ",\"includeThoughts\":true}");
        }
    }
    if schema.len > 0 {
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let shape, problem = json::parse(schema, nodes, decoded);
        if problem.len > 0 || !value::is_object(shape) || with_tools { return false; }
        out.append(",\"responseMimeType\":\"application/json\",\"responseJsonSchema\":");
        value::write(out, shape);
    }
    out.push('}');
    if with_tools && !gemini_declarations(out, run, child, host) { return false; }
    out.push('}');
    return out.len <= GEMINI_BYTES;
}

fn foreign_state(history: const u8[:]) -> bool {
    if find(history, "\"_aster_gemini\"") < 0 { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let raw = str("[", history, "]");
    let list, error = json::parse(raw, nodes, decoded);
    guard list else { return true; }
    if error.len != 0 { return true; }
    json::each(list) { message => if json::member(message, "_aster_gemini") { return true; } }
    return false;
}
