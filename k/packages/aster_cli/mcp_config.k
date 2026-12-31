// The terminal MCP management commands share their TOML files with the
// existing CLI. Transport admission and workspace trust remain the ACP host's.
namespace mcp_cli;
import std;
import os;
import path;
import json;
import toml;
import .plugin_config;
import text.unicode;
import aster_core.config_paths;
import aster_core.store_files;
import aster_core.connectors;
import aster_core.connector_values;
import aster_core.value;

const MAX_FILE = 1048576;
struct Server {
    declaration: connector::Declaration,
    target: u8[] = "",
    scope: u8[] = "",
    file: u8[] = "",
    listing: u8[] = "",
}

fn valid_name(name: const u8[:]) -> bool {
    return connector::identifier(name) && !contains(name, '.');
}

fn lookup(items: const Server[:], name: const u8[:], file: const u8[:] = "") -> i64 {
    var last = -1;
    for entry, i in items {
        if entry.declaration.name == name && (file.len == 0 || entry.file == file) { last = i; }
    }
    return last;
}

fn extract(doc: toml::Doc&, name: const u8[:], scope: const u8[:], file: const u8[:], items: Server[>..]&) -> bool {
    let base = str("mcp_servers.", name, ".");
    var command: u8[>..] = [];
    var url: u8[>..] = [];
    var kind: u8[>..] = [];
    var args: u8[>..] = [];
    var pairs: connector::Pair[>..] = [];
    var enabled = true;
    for row in doc.entries {
        let key = doc.key_buf[row.key_start..row.key_start+row.key_len];
        if !starts_with(key, base[..]) { continue; }
        let attr = key[base.len..];
        if attr == "command" { if !toml::get_str(doc, key, command) || command.len == 0 || contains(command[..], 0) { return false; } }
        else if attr == "url" { if !toml::get_str(doc, key, url) || !connector::target(url) { return false; } }
        else if attr == "type" { if !toml::get_str(doc, key, kind) || (kind[..] != "sse" && kind[..] != "http" && kind[..] != "stdio") { return false; } }
        else if attr == "enabled" {
            let on, ok = toml::get_bool(doc, key);
            if !ok { return false; }
            enabled = on;
        } else if attr == "args" { if toml::array_len(doc, key) < 0 { return false; } }
        else if !starts_with(attr, "headers.") && !starts_with(attr, "env.") { return false; }
    }
    let remote = url.len != 0;
    if remote == (command.len != 0) || (kind.len > 0 && remote == (kind[..] == "stdio")) { return false; }
    let pair_type = if remote { "headers." } else { "env." };
    for row in doc.entries {
        let key = doc.key_buf[row.key_start..row.key_start+row.key_len];
        if !starts_with(key, base[..]) { continue; }
        let attr = key[base.len..];
        if !contains(attr, '.') { continue; }
        var data: u8[>..] = [];
        if !starts_with(attr, pair_type) || !toml::get_str(doc, key, data) ||
            !connector::add_pair(pairs, attr[pair_type.len..], data, remote) { return false; }
    }
    var wire: u8[>..] = [];
    var map: u8[>..] = [];
    if !connector::emit_pairs(pairs, map, wire, remote) { return false; }
    var render = str(command[..], url[..]);
    let key = str(base[..], "args");
    let count = toml::array_len(doc, key);
    if count > 128 || (remote && count > 0) { return false; }
    args.push('[');
    for i in max(count, 0) {
        var data: u8[>..] = [];
        if !toml::array_get_str(doc, key, i, data) || contains(data[..], 0) { return false; }
        if i > 0 { args.push(','); }
        json::format_string(args, data);
        format(render, " ", data[..]);
    }
    args.push(']');
    var item = connector::Declaration {
        name: name, command: command[..], args: args[..], enabled: enabled, host: scope == "user",
        url: url[..], legacy: kind[..] == "sse",
        headers: if remote { wire[..] } else { "" }, environment: if remote { "" } else { wire[..] },
        header_map: if remote { map[..] } else { "{}" }, env_map: if remote { "{}" } else { map[..] }, ..
    };
    var listing: u8[>..] = [];
    if remote {
        format(listing, "{\"url\":", value::quoted(url)[..]);
        if kind.len > 0 { format(listing, ",\"type\":", value::quoted(kind)[..]); }
    } else {
        format(listing, "{\"command\":", value::quoted(command)[..], ",\"args\":", args[..]);
    }
    if pairs.len > 0 { format(listing, if remote { ",\"headers\":" } else { ",\"env\":" }, map[..]); }
    let saved = Server { declaration: copy(item), target: render[..], scope: scope, file: file, listing: listing[..] };
    items.push(copy(saved));
    return true;
}

// The standard parser stores flattened keys and omits empty tables. Use
// its key reader for source edits too, rejecting ambiguous literal dots.
fn line_key(line: const u8[:], table: bool, key: u8[>..]&) -> bool {
    let repeated = table && starts_with(line, "[[");
    var pos = if repeated { 2 } else if table { 1 } else { 0 };
    if !toml::parse_key_path(line, pos, key) || pos >= line.len { return false; }
    if repeated { return key[..] == "marketplace.sources" && starts_with(line[pos..], "]]"); }
    return if table { line[pos] == ']' } else { line[pos] == '=' };
}

fn tables_valid(data: const u8[:]) -> bool {
    var seen = str("\n");
    var group = false;
    for line in split(data, '\n') {
        let clean = trim(line);
        if starts_with(clean, "[[") { group = false; continue; }
        let table = starts_with(clean, "[");
        if !table && (clean.len == 0 || clean[0] == '#' || !contains(clean, '=')) { continue; }
        var key: u8[>..] = [];
        if !line_key(clean, table, key) {
            if table { return false; }
            continue;
        }
        if table {
            if find(seen[..], str("\n", key[..], "\n")[..]) >= 0 { return false; }
            format(seen, key[..], "\n");
            group = key[..] == "mcp_servers" || starts_with(key[..], "mcp_servers.");
        }
        if !group && !starts_with(key[..], "mcp_servers.") { continue; }
        var quote: u8 = 0;
        var escape = false;
        for ch in clean {
            if escape { escape = false; continue; }
            if quote != 0 {
                if ch == '.' { return false; }
                if quote == '"' && ch == '\\' { escape = true; }
                if ch == quote { quote = 0; }
            } else if ch == '"' || ch == '\'' { quote = ch; }
            else if ch == ']' || ch == '=' { break; }
        }
    }
    return true;
}

fn decode(data: const u8[:], file: const u8[:], scope: const u8[:], items: Server[>..]&, disabled: u8[>..]&, selected: const u8[:] = "") -> bool {
    var doc = toml::Doc { .. };
    if data.len > MAX_FILE || !unicode::valid_utf8(data) || contains(data, 0) || pluginprefs::parse(data, doc) < 0 || !tables_valid(data) { return false; }
    if toml::has(doc, "disabled_mcp_servers") {
        let n = toml::array_len(doc, "disabled_mcp_servers");
        if n < 0 || n > 1024 { return false; }
        for i in n {
            var name: u8[>..] = [];
            if !toml::array_get_str(doc, "disabled_mcp_servers", i, name) || !valid_name(name) { return false; }
            format(disabled, name[..], "\n");
        }
    }
    for row in doc.entries {
        let key = doc.key_buf[row.key_start..row.key_start+row.key_len];
        if !starts_with(key, "mcp_servers.") { continue; }
        let name, _, found = split_once(key[12..], '.');
        if selected.len > 0 && name != selected { continue; }
        if !found || !valid_name(name) { return false; }
        if lookup(items, name, file) >= 0 { continue; }
        if items.len >= 256 || !extract(doc, name, scope, file, items) { return false; }
    }
    return true;
}

fn read_config(file: const u8[:], raw: u8[>..]&) -> bool {
    let folder = stat_kind(path::dir(file), false);
    if folder != 0 && folder != 2 { return false; }
    return stat_kind(file, false) == 0 || store::read_bounded(file, MAX_FILE, raw);
}

fn disabled_name(names: const u8[:], name: const u8[:]) -> bool {
    for part in split(names, '\n') { if part == name { return true; } }
    return false;
}

// Only replace explicitly delimited tables. Refuse ambiguous dotted-key
// rewrites, and parse the result again before publishing the atomic update.
fn rewrite(raw: const u8[:], name: const u8[:], action: const u8[:], section: const u8[:],
           disabled: const u8[:], out: u8[>..]&) -> bool {
    let toggle = action == "disable" || action == "enable" || action == "unstick";
    let off = action == "disable";
    let update_disabled = action != "unstick" && (off || disabled_name(disabled, name));
    if update_disabled {
        var names: u8[>..] = [];
        for part in split(disabled, '\n') {
            if part.len == 0 || part == name { continue; }
            if names.len > 0 { names.append(", "); }
            json::format_string(names, part);
        }
        if off {
            if names.len > 0 { names.append(", "); }
            json::format_string(names, name);
        }
        if names.len > 0 { format(out, "disabled_mcp_servers = [", names[..], "]\n\n"); }
    }
    let table = str("mcp_servers.", name);
    var omit = false;
    var in_server = false;
    var in_group = false;
    var skipping_array = false;
    var root_level = true;
    var previous = false;
    for line in split(raw, '\n') {
        let clean = trim(line);
        var key: u8[>..] = [];
        let header = starts_with(clean, "[");
        if header {
            root_level = false;
            if !line_key(clean, true, key) { return false; }
            in_server = key[..] == table[..];
            in_group = key[..] == "mcp_servers";
            previous = previous || in_server;
            omit = !toggle && (in_server || starts_with(key[..], str(table[..], ".")[..]));
        }
        if omit { continue; }
        let assignment = !header && contains(clean, '=') && line_key(clean, false, key);
        if assignment && ((root_level && starts_with(key[..], str(table[..], ".")[..])) ||
            (in_group && starts_with(key[..], str(name, ".")[..]))) { return false; }
        if skipping_array || (update_disabled && assignment && root_level && key[..] == "disabled_mcp_servers") {
            // All array values were validated as server identifiers in decode.
            let values, _, _ = split_once(clean, '#');
            skipping_array = !contains(values, ']');
            continue;
        }
        if toggle && in_server && assignment && key[..] == "enabled" {
            format(out, "enabled = ", if off { "false" } else { "true" }, "\n");
            continue;
        }
        if clean.len == 0 && (out.len == 0 || ends_with(out[..], "\n\n")) { continue; }
        format(out, line, "\n");
    }
    if skipping_array || (action == "remove" && !previous) { return false; }
    while ends_with(out[..], "\n\n") { out.pop(); }
    if section.len > 0 {
        if out.len > 0 { out.push('\n'); }
        out.append(section);
    }
    return true;
}

fn print_json(compact: const u8[:]) {
    var out: u8[>..] = [];
    var depth = 0;
    var quoted = false;
    var escaped = false;
    for ch, i in compact {
        if quoted {
            out.push(ch);
            if escaped { escaped = false; }
            else if ch == '\\' { escaped = true; }
            else if ch == '"' { quoted = false; }
            continue;
        }
        if ch == '"' { quoted = true; }
        let close = ch == ']' || ch == '}';
        let start = ch == '[' || ch == '{';
        if !close { out.push(ch); }
        if ch == ':' { out.push(' '); }
        if start { depth++; }
        if close { depth--; }
        if (close && !contains("[{", compact[i-1])) || (start && !contains("]}", compact[i+1])) || ch == ',' {
            out.push('\n');
            for _ in depth { out.append("  "); }
        }
        if close { out.push(ch); }
    }
    print(out[..]);
}
