// Host declarations are explicit consent. Workspace declarations must match
// a complete content digest in the user state store, outside the workspace.
namespace mcp;
import std;
import os;
import json;
import sync;
import .approvals;
import .stdio_rpc;
import .connectors;
import .mcp_http;
import .plugin_content;
import aster_os;
import .config;
import .store;
import .process;
import .value;
import .permission_rules;

fn valid_hash(hash: const u8[:]) -> bool {
    if hash.len != 64 { return false; }
    for c in hash { if !contains("0123456789abcdef", c) { return false; } }
    return true;
}

fn trusted(workspace: const u8[:], hash: const u8[:], save: bool) -> bool {
    if !save && !valid_hash(hash) { return false; }
    if hash.len == 0 || hash.len > 65536 { return false; }
    var dir: u8[>..] = [];
    if !approvals::state_dir(workspace, save, dir) { return false; }
    // The handshake may run in a nested worker. Keep this literal local
    // until the upstream compiler includes transitive worker constants.
    let path = config::join_path(dir, "workspace-mcp-trust.json");
    let lock = config::join_path(dir, ".mcp-trust-write");
    if save && !os_detail::make_dir_exclusive(lock) { return false; }
    defer { if save { delete_dir(lock); } }
    var buf: u8[>..] = [];
    var found = false;
    var ids: u8[>..] = [];
    if stat_kind(path, false) != 0 {
        if !store::read_bounded(path, 1048576, buf) { return false; }
        var doc: json::Node[>..] = [];
        var raw: u8[>..] = [];
        let root, err = json::parse(buf, doc, raw);
        let entries = json::member(root, "trusted");
        guard entries else { return false; }
        if err.len > 0 || value::number(root, "version") != 1 || !value::is_array(entries) { return false; }
        json::each(entries) { entry =>
            let id, ok = json::as_string(entry);
            if !ok || !valid_hash(id) { return false; }
            if id == hash { found = true; }
            format(ids, "\"", id, "\",");
        }
    }
    if !save { return found; }
    // Validate the whole selection before publishing a single replacement.
    var changed = false;
    for digest in split(hash, '\n') {
        if !valid_hash(digest) { return false; }
        let row = str("\"", digest, "\",");
        if find(ids[..], row[..]) < 0 { ids.append(row[..]); changed = true; }
    }
    if !changed { return true; }
    ids.pop();
    let state = str("{\"version\":1,\"trusted\":[", ids[..], "]}\n");
    return state.len <= 1048576 && store::write_private(path, state);
}

fn allowed(workspace: const u8[:], item: const connector::Declaration&) -> bool {
    if !item.enabled { return false; }
    if item.binding != 0 {
        return item.host && filelock::matches_directory(item.binding, workspace) &&
            plugin::verified(item.directory, item.content) && stat_kind(item.command, false) == 1;
    }
    return item.host || trusted(workspace, connector::digest(workspace, item), false);
}

fn cli(workspace: const u8[:], cat: const config::Catalog&, id: const u8[:]) -> bool {
    var match_id: u8[>..] = [];
    let all = permissions::lowercase(id)[..] == "all";
    if id.len > 64 { return false; }
    for item in cat.connectors {
        if item.host { continue; }
        let hash = connector::digest(workspace, item);
        if id.len == 0 {
            let status = if trusted(workspace, hash, false) { "trusted" } else { "pending" };
            print(hash[..12], "  ", status, "  ", item.name, "  ", summary(item));
        } else if (all || starts_with(hash[..], id)) && !trusted(workspace, hash, false) {
            if !all && match_id.len > 0 { return false; }
            if match_id.len > 0 { match_id.push('\n'); }
            match_id.append(hash[..]);
        }
    }
    if id.len == 0 || (all && match_id.len == 0) { return true; }
    if match_id.len == 0 || !trusted(workspace, match_id, true) { return false; }
    for digest in split(match_id[..], '\n') { print("Trusted workspace MCP declaration ", digest[..12]); }
    return true;
}

fn configured_names(cat: const config::Catalog&) -> u8[>..] {
    var out = str("[");
    for item in cat.connectors {
        if !item.enabled { continue; }
        if out.len > 1 { out.push(','); }
        json::format_string(out, item.name);
    }
    out.push(']');
    return out;
}

fn admission(workspace: const u8[:], cat: const config::Catalog&) -> u8[>..] {
    var out = str("[");
    var names = str("[");
    for item in cat.connectors {
        if item.host { continue; }
        let hash = connector::digest(workspace, item);
        if trusted(workspace, hash, false) {
            if names.len > 1 { names.push(','); }
            json::format_string(names, item.name);
            continue;
        }
        if out.len > 1 { out.push(','); }
        format(out, "{\"id\":\"", hash[..], "\",\"trusted\":false,\"name\":", value::quoted(item.name)[..],
            ",\"summary\":", value::quoted(summary(item))[..], "}");
    }
    return str("{\"pending\":", out[..], "],\"trusted\":", names[..],
        "],\"trustCommand\":\"aster-acp --trust-workspace-mcp <id|all>\"}");
}

fn initialize_frame() -> const u8[:] { return """{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"aster","version":"9.5.2"}}}"""; }
fn initialized_frame() -> const u8[:] { return """{"jsonrpc":"2.0","method":"notifications/initialized","params":{}}"""; }
fn list_frame() -> const u8[:] { return """{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"""; }

fn summary(item: const connector::Declaration&) -> u8[>..] {
    if item.url.len == 0 { return str(item.command, " ", item.args); }
    let public, _, _ = split_once(item.url, '?');
    return str(if item.legacy { "http " } else { "streamable-http " }, public);
}

fn exchange(workspace: const u8[:], item: const connector::Declaration&, request: const u8[:], cancel: sync::CancelToken,
            timeout: i64, result: u8[>..]&) -> bool {
    if !allowed(workspace, item) || request.len > 1048576 { return false; }
    if item.url.len > 0 { return bridge_http::exchange(item, cancel, timeout, result, initialize_frame(), initialized_frame(), request); }
    var argv: u8[>..] = [];
    if !connector::argv(item, argv) { return false; }
    var peer = rpc::Peer { .. };
    if !rpc::open(peer, argv, workspace, cancel, timeout, false, item.environment, true) { return false; }
    defer rpc::close(peer);
    var first: u8[>..] = [];
    if !rpc::send(peer, initialize_frame()) || !rpc::reply(peer, 1, first) { return false; }
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let body, problem = json::parse(first, nodes, buf);
    let version = value::text(body, "protocolVersion");
    if problem.len != 0 || version.len == 0 || version.len > 64 { return false; }
    if !rpc::send(peer, initialized_frame()) || !rpc::send(peer, request) || !rpc::reply(peer, 2, result) { return false; }
    return result.len > 1 && result.len <= 4194304 && result[0] == '{';
}

fn discover_one(workspace: const u8[:], item: const connector::Declaration&, cancel: sync::CancelToken, out: u8[>..]&) -> i64 {
    var body: u8[>..] = [];
    if !exchange(workspace, item, list_frame(), cancel, min(5000, item.timeout * 1000), body) { return -1; }
    var doc: json::Node[>..] = [];
    var text: u8[>..] = [];
    let root, err = json::parse(body, doc, text);
    let available = json::member(root, "tools");
    var count = 0;
    if err.len != 0 || !value::is_array(available) { return -1; }
    if available {
        json::each(available) { tool =>
            let name = value::text(tool, "name");
            let schema = json::member(tool, "inputSchema");
            var ok = name.len > 0 && name.len + item.name.len < 119 && value::is_object(schema);
            for c in name { if !ascii::is_alnum(c) && !contains("_.-", c) { ok = false; } }
            if ok {
                let key = str("mcp__", item.name, "__", name);
                let descriptor = str("{\"name\":", value::quoted(key)[..], ",\"description\":", value::quoted(value::text(tool, "description"))[..],
                    ",\"parameters\":", value::encode(schema)[..], "}");
                if out.len + descriptor.len + 1 <= 262144 {
                    if out.len != 0 { out.push(','); }
                    out.append(descriptor[..]);
                    count++;
                } else { return -1; }
            }
        }
    }
    return count;
}

fn offered(remote: const u8[:], name: const u8[:]) -> bool {
    let raw = str("[", remote, "]");
    var doc: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let catalog, err = json::parse(raw, doc, strings);
    guard catalog else { return false; }
    if err.len > 0 { return false; }
    var count = 0;
    json::each(catalog) { item => if value::text(item, "name") == name { count++; } }
    return count == 1;
}

fn invoke(workspace: const u8[:], items: const connector::Declaration[:], remote: const u8[:], name: const u8[:],
          args: json::Node?, token: sync::CancelToken, out: u8[>..]&) -> bool {
    if !offered(remote, name) || !value::is_object(args) { out.append("MCP tool is unavailable"); return false; }
    for item in items {
        let prefix = str("mcp__", item.name, "__");
        if !starts_with(name, prefix[..]) { continue; }
        let request = str("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":",
            value::quoted(name[prefix.len..])[..], ",\"arguments\":", value::encode(args)[..], "}}");
        var response: u8[>..] = [];
        if !exchange(workspace, item, request, token, item.timeout * 1000, response) {
            out.append("MCP request failed or trust was revoked");
            return false;
        }
        var doc: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let root, err = json::parse(response, doc, buf);
        if err.len > 0 || !value::is_object(root) { return false; }
        out.append(response[..]);
        return !value::flag(root, "isError");
    }
    out.append("Unknown MCP server");
    return false;
}
