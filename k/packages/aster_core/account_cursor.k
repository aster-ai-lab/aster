// Host account discovery never takes the endpoint, account identity or
// authentication headers from a workspace or from the model list.
namespace accounts;
import std;
import base64;
import json;
import time;
import http.client;
import .accounts;
import .config;
import .value;

fn cursor_origin(value: const u8[:]) -> u8[>..] {
    let raw = trim(value);
    var parsed = http::ParsedUrl { .. };
    if !http::parse_url(raw, parsed) || parsed.host_header.len > 1976 { return str("https://api2.cursor.sh"); }
    return str(if parsed.is_https { "https://" } else { "http://" }, parsed.host_header[..]);
}

fn cursor_identity(login: json::Node?) -> bool {
    let info = json::member(login, "authInfo");
    for field in ["email", "authId", "userId", "displayName"] {
        if trim(value::text(info, field)).len > 0 { return true; }
    }
    return false;
}

fn cursor_usable(token: const u8[:]) -> bool {
    if token.len == 0 || token.len > 8192 || !config::clean(token) { return false; }
    let head, rest, first = split_once(token, '.');
    let body, tail, second = split_once(rest, '.');
    if !first || !second || head.len == 0 || body.len == 0 || tail.len == 0 || contains(tail, '.') { return true; }
    var bytes: u8[>..] = [];
    if !base64::decode_url(bytes, body) { return true; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let doc, err = json::parse(bytes, nodes, decoded);
    if err.len > 0 { return true; }
    return value::number(doc, "exp") > time::now_unix();
}

fn cursor_options(login: json::Node?, version: const u8[:], output: u8[..4096]&) {
    let ghost, present = json::as_bool(json::member(json::member(login, "privacyCache"), "ghostMode"));
    let client = trim(version);
    let valid = client.len > 0 && client.len <= 128 && !contains(client, ' ') && config::clean(client);
    output.append("x-cursor-client-type: cli\r\nx-cursor-client-version: ");
    output.append(if valid { client } else { "cli" });
    output.append("\r\nx-ghost-mode: ");
    output.append(if present && !ghost { "false\r\n" } else { "true\r\n" });
}

fn menu_line(raw: const u8[:]) -> u8[>..] {
    var line: u8[>..] = [];
    var i = 0;
    while i < raw.len {
        if raw[i] == 27 && i + 1 < raw.len && raw[i + 1] == '[' {
            i += 2;
            while i < raw.len {
                let c = raw[i];
                i++;
                if (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') { break; }
            }
        } else { line.push(raw[i]); i++; }
    }
    return line;
}

fn cursor_label(name: const u8[:]) -> const u8[:] {
    let label = trim(name);
    if label.len == 0 { return "model"; }
    for suffix in [" (current, default)", " (current)", " (default)"] {
        if ends_with(label, suffix) && label.len > suffix.len {
            return trim(label[..label.len - suffix.len]);
        }
    }
    return label;
}

fn cursor_catalog(cat: config::Catalog&, p: i64, data: const u8[:]) {
    let start = cat.models.len;
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let catalog, err = json::parse(data, nodes, decoded);
    if err.len == 0 {
        var entries = json::member(catalog, "models");
        if value::is_array(catalog) { entries .= catalog; }
        if entries && value::is_array(entries) {
            json::each(entries) { item =>
                let display = trim(value::text(item, "displayModelId"));
                let id = if display.len == 0 { trim(value::text(item, "modelId")) } else { display };
                add(cat, p, id, trim(value::text(item, "displayName")), "", 0);
            }
        }
    } else {
        for raw in split(data, '\n') {
            let line = menu_line(raw);
            let text = trim(line[..]);
            let pos = find(text, " - ");
            if pos > 0 && !starts_with(text, "Tip:") {
                add(cat, p, trim(text[..pos]), cursor_label(text[pos + 3..]), "", 0);
            }
        }
    }
    if cat.models.len == start { return; }
    var preferred = start;
    var found = false;
    for i in start..cat.models.len {
        cat.models[i].control.mode.append("preset");
        let id = cat.models[i].id;
        if !found && !http::eq_ci(id, "auto") && !http::eq_ci(id, "default") {
            preferred = i;
            found = true;
        }
    }
    if cat.preferred.len == 0 || env_flag("ASTER_PREFER_CURSOR") {
        cat.preferred.clear();
        format(cat.preferred, "cursor/", cat.models[preferred].id[..]);
    }
}
