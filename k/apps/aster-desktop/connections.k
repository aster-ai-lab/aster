// The private overlay contains connection metadata and ACL environment references.
// Only the bundled ACP worker receives resolved credentials.
namespace desktopconnections;

import std;
import os;
import json;
import http.client;
import aster_core.config;
import aster_core.store;
import aster_core.value;
import .window;

fn file(state: const u8[:]) -> u8[>..] {
    return config::join_path(state, "desktop-providers.acl");
}

fn read(state: const u8[:], records: u8[>..]&) -> bool {
    let path = file(state);
    if stat_kind(path, false) == 0 { records.append("[]"); return true; }
    var raw: u8[>..] = [];
    if !store::read_bounded(path, 1048576, raw) || !starts_with(raw, "# ") { return false; }
    let header, _, _ = split_once(raw[..], '\n');
    records.append(header[2..]);
    return true;
}

fn vault(method: const u8[:], p: json::Node?, credential: const u8[:], key: const u8[:], out: u8[>..]&) -> bool {
    var extra = str("\"provider\":", value::quoted(value::text(p, "id"))[..],
        ",\"protocol\":", value::quoted(value::text(p, "protocol"))[..],
        ",\"endpoint\":", value::quoted(value::text(p, "endpoint"))[..]);
    if method == "provider.saveKey" { format(extra, ",\"apiKey\":", value::quoted(key)[..]); }
    else { format(extra, ",\"credential\":", value::quoted(credential)[..]); }
    var result: u8[>..] = [];
    if !desktopwindow::request(method, extra, 5000, result) { return false; }
    if method == "provider.deleteKey" { return true; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let reply, err = json::parse(result, nodes, strings);
    if err.len > 0 { return false; }
    let raw = value::text(reply, if method == "provider.saveKey" { "credential" } else { "apiKey" });
    if raw.len == 0 || raw.len > 2048 || !config::clean(raw) { return false; }
    out.append(raw);
    return true;
}

fn prepare(state: const u8[:], argv: u8[>..]&, environment: u8[>..]&) -> bool {
    let path = file(state);
    if stat_kind(path, false) == 0 { return true; }
    var raw: u8[>..] = [];
    if !read(state, raw) { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let list, err = json::parse(raw, nodes, strings);
    if err.len > 0 || !value::is_array(list) { return false; }
    guard list else { return false; }
    format(argv, "--desktop-catalog\0--config-overlay\0", path[..], "\0");
    var index = 0;
    json::each(list) { p =>
        let models = json::member(p, "models");
        if !value::flag(p, "disabled") && models && models.first {
            let id = value::text(p, "credential");
            let name = value::text(p, "keyEnv");
            if id.len > 0 || name.len > 0 {
                var key: u8[>..] = [];
                let ok = if id.len > 0 { vault("provider.readKey", p, id, "", key) }
                    else { valid_env(name) && env(name, key) && key.len > 0 && key.len <= 8192 && config::clean(key) };
                if ok { format(environment, "ASTER_DESKTOP_KEY_", index, "=", key[..], "\0"); }
                else { format(argv, "--unavailable-provider\0", value::text(p, "id"), "\0"); }
            }
        }
        index++;
    }
    return true;
}

fn valid_env(name: const u8[:]) -> bool {
    if name.len == 0 || name.len > 128 || (name[0] >= '0' && name[0] <= '9') { return false; }
    for c in name {
        if !(c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '_') { return false; }
    }
    var upper = str(name);
    to_upper(upper);
    return !starts_with(upper, "ASTER_") && !starts_with(upper, "TOWORK_");
}

fn valid(p: json::Node?) -> bool {
    if !value::fields(p, " id disabled scope protocol endpoint keyEnv models credential modelNames modelSettings ") { return false; }
    let id = value::text(p, "id");
    if id.len == 0 || id.len > 64 || id == "aster" { return false; }
    for c in id {
        if !(c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '_' || c == '-') { return false; }
    }
    let scope = value::text(p, "scope");
    if scope.len > 0 && scope != "connection" { return false; }
    let protocol = value::text(p, "protocol");
    if protocol != "openai" && protocol != "openai-responses" && protocol != "anthropic" && protocol != "glm" && protocol != "gemini" { return false; }
    let endpoint = value::text(p, "endpoint");
    var target = http::ParsedUrl { .. };
    if endpoint.len == 0 || endpoint.len > 1984 || !http::parse_url(endpoint, target) { return false; }
    for c in endpoint { if c <= 32 || c == 127 || contains("?#@\\", c) { return false; } }
    if !target.is_https && target.host[..] != "localhost" && target.host[..] != "127.0.0.1" && target.host[..] != "::1" { return false; }
    let name, ok = json::as_string(json::member(p, "keyEnv"));
    if !ok || (name.len > 0 && (!valid_env(name) || json::member(p, "credential"))) { return false; }
    let _, has_disabled = json::as_bool(json::member(p, "disabled"));
    if !has_disabled { return false; }
    let credential = json::member(p, "credential");
    if credential && value::text(p, "credential").len != 64 { return false; }
    let models = json::member(p, "models");
    if !value::is_array(models) { return false; }
    guard models else { return false; }
    var seen = str("\0");
    var count = 0;
    json::each(models) { row =>
        let model, valid_id = json::as_string(row);
        if !valid_id || model.len == 0 || model.len > 160 || count >= 128 { return false; }
        for c in model {
            if !(c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || contains("_./:@+-", c)) { return false; }
        }
        if find(seen, str("\0", model, "\0")[..]) >= 0 { return false; }
        seen.append(model); seen.push(0);
        count++;
    }
    for label in ["modelNames", "modelSettings"] {
        let meta = json::member(p, label);
        if meta {
            if !value::is_object(meta) { return false; }
            json::each(meta) { item =>
                if find(seen, str("\0", item.key, "\0")[..]) < 0 { return false; }
                if label == "modelNames" {
                    let title, named = json::as_string(item);
                    if !named || title.len == 0 || title.len > 256 || !config::clean(title) { return false; }
                } else {
                    if !value::fields(item, " context output reasoning attachment toolCall temperature ") { return false; }
                    let context = value::number(item, "context", -1);
                    let output = value::number(item, "output", -1);
                    if context < 0 || output < 0 || (context > 0 && output > context) { return false; }
                    for flag in ["reasoning", "attachment", "toolCall", "temperature"] {
                        let _, boolean = json::as_bool(json::member(item, flag));
                        if !boolean { return false; }
                    }
                }
            }
        }
    }
    return true;
}

fn append_overlay(out: u8[>..]&, p: json::Node?, slot: i64) {
    let models = json::member(p, "models");
    guard models else { return; }
    if value::flag(p, "disabled") || !models.first { return; }
    format(out, "providers ", value::quoted(value::text(p, "id"))[..], " {\n  protocol = ",
        value::quoted(value::text(p, "protocol"))[..], "\n  base_url = ", value::quoted(value::text(p, "endpoint"))[..], "\n");
    json::each(models) { row =>
        let model, _ = json::as_string(row);
        format(out, "  models ", value::quoted(model)[..], " {\n");
        if value::text(p, "credential").len > 0 || value::text(p, "keyEnv").len > 0 {
            format(out, "    api_key = env(\"ASTER_DESKTOP_KEY_", slot, "\")\n");
        }
        let name = value::text(json::member(p, "modelNames"), model);
        if name.len > 0 { format(out, "    name = ", value::quoted(name)[..], "\n"); }
        let settings = json::member(json::member(p, "modelSettings"), model);
        if settings {
            format(out, "    reasoning = ", value::flag(settings, "reasoning"),
                "\n    attachment = ", value::flag(settings, "attachment"),
                "\n    tool_call = ", value::flag(settings, "toolCall"),
                "\n    temperature = ", value::flag(settings, "temperature"),
                "\n    limit = { context = ", value::number(settings, "context"),
                "\n      output = ", value::number(settings, "output"), " }\n");
        }
        out.append("  }\n");
    }
    out.append("}\n");
}

fn render(state: const u8[:], records: const u8[:], out: u8[>..]&, save: bool) -> bool {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let list, err = json::parse(records, nodes, strings);
    if err.len > 0 || !value::is_array(list) { return false; }
    guard list else { return false; }
    let path = file(state);
    var content = str("# ", records, "\n");
    var slot = 0;
    out.append("[");
    json::each(list) { p =>
        if slot >= 32 || !valid(p) { return false; }
        if slot > 0 { out.push(','); }
        let name = value::text(p, "keyEnv");
        var v: u8[>..] = [];
        let present = name.len == 0 || (valid_env(name) && env(name, v) && v.len > 0);
        format(out, "{\"provider\":", value::encode(p)[..], ",\"overlayPath\":", value::quoted(path)[..],
            ",\"keyEnvSet\":", present, "}");
        if save { append_overlay(content, p, slot); }
        slot++;
    }
    out.push(']');
    return !save || (content.len <= 1048576 && store::private_dir(state) && store::write_private(path, content));
}

fn change(state: const u8[:], params: json::Node?, out: u8[>..]&) -> const u8[:] {
    var records: u8[>..] = [];
    if !read(state, records) { return "internal"; }
    let action = value::text(params, "action");
    if !value::fields(params, if action == "list" { " action " } else if action == "saveKey" { " action provider apiKey " }
        else if action == "remove" { " action id " } else { " action provider " }) { return "bad_request"; }
    if action == "list" {
        if !render(state, records, out, false) { return "internal"; }
        return "";
    }
    let remove = action == "remove";
    let new_key = action == "saveKey";
    if !remove && !new_key && action != "save" { return "bad_request"; }
    let p = json::member(params, "provider");
    let id = if remove { value::text(params, "id") } else { value::text(p, "id") };
    if id.len == 0 || (!remove && !valid(p)) { return "bad_request"; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let list, err = json::parse(records, nodes, strings);
    if err.len > 0 || !value::is_array(list) { return "internal"; }
    guard list else { return "internal"; }
    var next = str("[");
    var previous = list.first;
    while previous && value::text(previous, "id") != id { previous .= previous.next; }
    if remove && !previous { return "not_found"; }
    let prior = value::text(previous, "credential");
    let keep = !remove && !new_key && value::text(p, "credential").len > 0;
    if keep && (prior != value::text(p, "credential") || value::text(previous, "endpoint") != value::text(p, "endpoint") ||
                value::text(previous, "protocol") != value::text(p, "protocol")) { return "bad_request"; }
    let env_name = value::text(p, "keyEnv");
    if env_name.len > 0 && !value::flag(p, "disabled") {
        var val: u8[>..] = [];
        if !env(env_name, val) || val.len == 0 { return "missing_provider_env"; }
    }
    var fresh: u8[>..] = [];
    var saved: u8[>..] = [];
    if new_key {
        let key = value::text(params, "apiKey");
        if key.len == 0 || key.len > 2048 || !config::clean(key) || env_name.len > 0 { return "bad_request"; }
        if !vault("provider.saveKey", p, "", key, fresh) { return "credential_store"; }
        format(saved, "{\"credential\":", value::quoted(fresh)[..]);
        if p {
            json::each(p) { field =>
                if field.key != "credential" {
                    format(saved, ",", value::quoted(field.key)[..], ":");
                    value::write(saved, field);
                }
            }
        }
        saved.push('}');
    } else if !remove { value::write(saved, p); }
    json::each(list) { item =>
        let replace = value::text(item, "id") == id;
        if !replace || !remove {
            if next.len > 1 { next.push(','); }
            if replace { next.append(saved[..]); } else { value::write(next, item); }
        }
    }
    if !previous {
        if next.len > 1 { next.push(','); }
        next.append(saved[..]);
    }
    next.push(']');
    var ignored: u8[>..] = [];
    if !render(state, next, out, true) {
        if fresh.len > 0 { vault("provider.deleteKey", p, fresh, "", ignored); }
        return "internal";
    }
    if prior.len > 0 && !keep && !vault("provider.deleteKey", previous, prior, "", ignored) {
        // Keep the reference reachable for a retry if the vault is locked.
        if !render(state, records, ignored, true) { return "internal"; }
        if fresh.len > 0 { vault("provider.deleteKey", p, fresh, "", ignored); }
        return "credential_store";
    }
    return "";
}
