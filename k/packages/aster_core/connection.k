// Provider declarations are overlaid field by field. A model may shadow a
// provider endpoint, credential or header without mutating its siblings.
namespace config;
import std;
import http.client;

fn api_field(key: const u8[:]) -> bool { return key == "api_key" || key == "apiKey"; }
fn url_field(key: const u8[:]) -> bool { return key == "base_url" || key == "baseUrl"; }
fn session_field(key: const u8[:]) -> bool { return key == "session_id_header" || key == "sessionIdHeader"; }

fn known_attribute(key: const u8[:], model: bool) -> bool {
    if api_field(key) || url_field(key) || session_field(key) || key == "headers" { return true; }
    if !model { return key == "protocol"; }
    for item in split("name family attachment reasoning reasoning_control reasoningControl toolCall tool_call temperature releaseDate release_date maxTokens contextTokens limit modalities cost", ' ') {
        if key == item { return true; }
    }
    return false;
}

fn protocol_name(name: const u8[:]) -> const u8[:] {
    let method = trim(name);
    if method == "openai" || method == "kimi" { return "openai"; }
    if method == "anthropic" || method == "claude" { return "anthropic"; }
    if method == "glm" || method == "zhipu" || method == "bigmodel" { return "glm"; }
    if method == "cursor" || method == "codex" || method == "openai-responses" || method == "gemini" { return method; }
    return "";
}

fn protocol_of(p: const Provider&) -> const u8[:] {
    if p.quark_account { return "quark"; }
    if p.protocol.len > 0 {
        if p.protocol[..] == "responses" { return "openai-responses"; }
        return protocol_name(p.protocol);
    }
    let method = protocol_name(p.id);
    if method.len > 0 && method != "openai" && method != "gemini" { return method; }
    var target = http::ParsedUrl { .. };
    if http::parse_url(p.url, target) {
        var address = str(p.url[..]);
        to_lower(address[..]);
        if target.host[..] == "api.anthropic.com" || ends_with(address[..], "/anthropic") ||
            find(address[..], "/anthropic/") >= 0 { return "anthropic"; }
    }
    return "openai";
}

fn header_name(s: const u8[:]) -> bool {
    if s.len == 0 || s.len > 128 { return false; }
    for c in s { if !ascii::is_alnum(c) && c != '-' { return false; } }
    let lower = str(s);
    to_lower(lower[..]);
    return lower[..] != "host" && lower[..] != "content-length" && lower[..] != "transfer-encoding" &&
        lower[..] != "connection" && lower[..] != "proxy-authorization";
}

fn header_lines(out: u8[>..]&, raw: const u8[:], overrides: const u8[:], session_header: const u8[:]) {
    for row in split(raw, '\n') {
        let name, _, has = split_once(row, ':');
        if !has || name.len == 0 || http::header_blob_has(overrides, name) { continue; }
        if session_header.len > 0 {
            let lowered = str(name);
            to_lower(lowered[..]);
            if lowered[..] == session_header { continue; }
        }
        out.append(row);
        out.push('\n');
    }
}

fn write_header(target: u8[..4096]&, key: const u8[:], val: const u8[:]) -> bool {
    let entry = str(key, ": ", val, "\r\n");
    var kept: u8[>..] = [];
    header_lines(kept, target, entry, "");
    if kept.len + entry.len > target.cap { return false; }
    target.clear();
    target.append(kept[..]);
    target.append(entry[..]);
    return true;
}

fn request_headers(provider: const Provider&, model: const Model&, session: const u8[:]) -> u8[>..] {
    var data: u8[>..] = [];
    let key = if model.session_header.len > 0 { model.session_header[..] } else { provider.session_header[..] };
    let lowered = if session.len > 0 { str(key) } else { str("") };
    to_lower(lowered[..]);
    header_lines(data, provider.headers, model.headers, lowered);
    header_lines(data, model.headers, "", lowered);
    if lowered.len > 0 && clean(session) { format(data, key, ": ", session, "\r\n"); }
    return data;
}

fn connection(base: const Provider&, model: const Model&) -> Provider {
    var p = copy(base);
    if model.url.len > 0 { p.url = model.url; }
    if model.has_key { p.key = model.key; }
    return p;
}

fn provider_number(cat: const Catalog&, id: const u8[:]) -> i64 {
    for p, index in cat.providers { if p.id[..] == id { return index; } }
    return -1;
}

fn declare_model(cat: Catalog&, index: i64, label: const u8[:]) -> i64 {
    if label.len > 1024 { return -1; }
    var m = Model { provider: index, .. };
    m.id.append(label);
    for previous, i in cat.models {
        if previous.provider == index && previous.id[..] == label {
            cat.models[i] = copy(m);
            return i;
        }
    }
    if cat.models.len >= 4096 { return -1; }
    cat.models.push(m);
    return cat.models.len - 1;
}
