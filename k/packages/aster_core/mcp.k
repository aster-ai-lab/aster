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

fn initialize_frame() -> const u8[:] { return """{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"aster","version":"9.5.3"}}}"""; }
fn initialized_frame() -> const u8[:] { return """{"jsonrpc":"2.0","method":"notifications/initialized","params":{}}"""; }
fn list_frame() -> const u8[:] { return """{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"""; }

fn summary(item: const connector::Declaration&) -> u8[>..] {
    if item.url.len == 0 { return str(item.command, " ", item.args); }
    let public, _, _ = split_once(item.url, '?');
    return str(if item.legacy { "http " } else { "streamable-http " }, public);
}

// Closed failure taxonomy shared by session _meta, /mcp, and strict handshake errors.
fn failure_code(raw: const u8[:]) -> const u8[:] {
    if raw == "resolve_failed" || raw == "spawn_failed" || raw == "initialize_timeout" ||
       raw == "initialize_failed" || raw == "tools_list_failed" || raw == "catalog_limit" ||
       raw == "call_timeout" || raw == "process_exited" || raw == "transport_failed" ||
       raw == "trust_revoked" || raw == "cancelled" { return raw; }
    if raw == "mcp_not_allowed" { return "trust_revoked"; }
    if raw == "mcp_invalid_command" { return "resolve_failed"; }
    if raw == "mcp_spawn_failed" { return "spawn_failed"; }
    if raw == "mcp_initialize_failed" || raw == "mcp_invalid_initialize" { return "initialize_failed"; }
    if raw == "mcp_tools_list_failed" || raw == "mcp_invalid_tools_list" { return "tools_list_failed"; }
    if raw == "mcp_catalog_limit" { return "catalog_limit"; }
    if raw == "mcp_cancelled" { return "cancelled"; }
    return "transport_failed";
}

fn code_retryable(code: const u8[:]) -> bool {
    let c = failure_code(code);
    return c == "spawn_failed" || c == "initialize_timeout" || c == "initialize_failed" ||
        c == "tools_list_failed" || c == "call_timeout" || c == "process_exited" || c == "transport_failed";
}

fn startup_ms(item: const connector::Declaration&) -> i64 {
    return max(1, min(120, item.startup_timeout)) * 1000;
}

fn push_json_item(list: u8[>..]&, entry: const u8[:]) {
    if entry.len == 0 { return; }
    if list.len > 1 { list.push(','); }
    list.append(entry);
}

fn status(item: const connector::Declaration&, stage: const u8[:], reason: const u8[:], retryable: bool) -> u8[>..] {
    // Host declarations retain their original session/new error contract.
    if item.host && (stage == "spawn" || stage == "initialize") && reason != "cancelled" {
        let code = if stage == "spawn" { "mcp_spawn_failed" } else { "mcp_initialize_failed" };
        return str("{\"server\":", value::quoted(item.name)[..], ",\"stage\":", value::quoted(stage)[..],
            ",\"reason_code\":", value::quoted(code)[..], ",\"retryable\":true}");
    }
    return str("{\"server\":", value::quoted(item.name)[..], ",\"stage\":", value::quoted(stage)[..],
        ",\"reason_code\":", value::quoted(failure_code(reason))[..], ",\"retryable\":", retryable, "}");
}

fn server_status(item: const connector::Declaration&, state: const u8[:], stage: const u8[:], reason: const u8[:],
                 retryable: bool, detail: const u8[:], tools: i64) -> u8[>..] {
    var code: u8[>..] = [];
    if reason.len > 0 { code.append(failure_code(reason)); }
    return str("{\"name\":", value::quoted(item.name)[..], ",\"server\":", value::quoted(item.name)[..],
        ",\"state\":", value::quoted(state)[..], ",\"stage\":", value::quoted(stage)[..],
        ",\"reason_code\":", value::quoted(code[..])[..], ",\"retryable\":", retryable,
        ",\"detail\":", value::quoted(detail)[..], ",\"tool_count\":", tools, "}");
}

// Deterministic, model-facing connector health summary; all text stays ASCII-bounded.
fn summary_from_statuses(statuses: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    var doc: json::Node[>..] = [];
    var raw: u8[>..] = [];
    let root, err = json::parse(statuses, doc, raw);
    guard root else { return out; }
    if err.len != 0 || !value::is_array(root) { return out; }
    var total = 0;
    var ready = 0;
    var disabled = 0;
    var failed = 0;
    json::each(root) { entry =>
        total++;
        let state = value::text(entry, "state");
        if state == "ready" { ready++; }
        else if state == "disabled" { disabled++; }
        else if state == "degraded" { failed++; }
    }
    if total == 0 { return out; }
    out.append(str("MCP connectors: ", total, " configured, ", ready, " ready"));
    if disabled > 0 { out.append(str(", ", disabled, " disabled")); }
    if failed > 0 { out.append(str(", ", failed, " unavailable")); }
    out.append(".\n");
    json::each(root) { entry =>
        if out.len < 7800 {
            let state = value::text(entry, "state");
            let name = value::text(entry, "name");
            if state == "degraded" {
                let code = value::text(entry, "reason_code");
                let stage = value::text(entry, "stage");
                let why = value::text(entry, "detail");
                out.append(str("- ", name, ": unavailable (stage=", stage, ", reason_code=", code, ") - ", why, "\n"));
            } else if state == "disabled" {
                out.append(str("- ", name, ": disabled by configuration (not connected)\n"));
            }
        }
    }
    if failed > 0 && out.len < 8192 {
        out.append("Unavailable MCP tools are not mounted. State these exact connector failure reasons if asked about MCP; do not inspect ~/.aster files to guess why.\n");
    }
    if out.len > 8192 { out.resize(8192, ' '); }
    return out;
}

fn exchange_detail(workspace: const u8[:], item: const connector::Declaration&, request: const u8[:], cancel: sync::CancelToken,
                   timeout: i64, result: u8[>..]&, reason: u8[>..]&, stage: u8[>..]&, detail: u8[>..]&, discovery: bool) -> bool {
    if !allowed(workspace, item) {
        stage.append("admission");
        reason.append("trust_revoked");
        detail.append(if item.enabled { "MCP server is not trusted for this workspace" } else { "MCP server is disabled by configuration" });
        return false;
    }
    if request.len > 1048576 {
        stage.append("admission");
        reason.append("transport_failed");
        detail.append("MCP request exceeds the 1 MiB limit");
        return false;
    }
    let boot_ms = startup_ms(item);
    if item.url.len > 0 {
        let budget = if discovery { boot_ms } else { min(3600000, boot_ms + max(1, timeout)) };
        let until = clock_ns() + budget * 1000000;
        if bridge_http::exchange(item, cancel, budget, result, initialize_frame(), initialized_frame(), request) { return true; }
        if sync::cancel_token_is_canceled(cancel) {
            stage.append(if discovery { "transport" } else { "tools/call" });
            reason.append("cancelled");
            detail.append("MCP request was cancelled");
        } else if clock_ns() >= until {
            if discovery {
                stage.append("initialize");
                reason.append("initialize_timeout");
                detail.append(str("MCP HTTP initialize or tools/list timed out after ", budget / 1000, "s"));
            } else {
                stage.append("tools/call");
                reason.append("call_timeout");
                detail.append(str("MCP HTTP tool call timed out after ", budget / 1000, "s; connector trust unchanged"));
            }
        } else {
            stage.append(if discovery { "transport" } else { "tools/call" });
            reason.append("transport_failed");
            detail.append(if discovery { "MCP HTTP discovery failed (unreachable endpoint, non-2xx status, or invalid response)" }
                else { "MCP HTTP tool call failed (unreachable endpoint, non-2xx status, or JSON-RPC error)" });
        }
        return false;
    }
    var argv: u8[>..] = [];
    if !connector::argv(item, argv) {
        stage.append("spawn");
        reason.append("resolve_failed");
        detail.append("MCP command declaration could not be converted into an argv list");
        return false;
    }
    let call_budget = max(1, min(3600000, timeout));
    var peer = rpc::Peer { .. };
    if !rpc::open(peer, argv, workspace, cancel, boot_ms, false, item.environment, true) {
        let rc = rpc::fail_code(peer);
        stage.append("spawn");
        if rc == "cancelled" {
            reason.append("cancelled");
            detail.append("MCP server startup was cancelled");
        } else if rc == "resolve_failed" || rc == "invalid_timeout" {
            reason.append("resolve_failed");
            detail.append("MCP command was not found on PATH or in the declared environment");
        } else if rc == "timeout" {
            reason.append("initialize_timeout");
            detail.append(str("MCP server did not start within ", boot_ms / 1000, "s startup timeout"));
        } else {
            reason.append("spawn_failed");
            detail.append("MCP server process could not be spawned");
        }
        return false;
    }
    defer rpc::close(peer);
    var first: u8[>..] = [];
    if !rpc::send(peer, initialize_frame()) || !rpc::reply(peer, 1, first) {
        let rc = rpc::fail_code(peer);
        stage.append("initialize");
        if rc == "timeout" {
            reason.append("initialize_timeout");
            detail.append(str("MCP initialize timed out after ", boot_ms / 1000, "s (startup_timeout_secs)"));
        } else if rc == "process_exited" {
            reason.append("process_exited");
            detail.append("MCP server process exited unexpectedly during initialize");
        } else if rc == "cancelled" {
            reason.append("cancelled");
            detail.append("MCP initialize was cancelled");
        } else {
            reason.append("initialize_failed");
            detail.append("MCP initialize handshake failed or returned an error");
        }
        return false;
    }
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let body, parse_error = json::parse(first, nodes, buf);
    let version = value::text(body, "protocolVersion");
    if parse_error.len != 0 || version.len == 0 || version.len > 64 {
        stage.append("initialize");
        reason.append("initialize_failed");
        detail.append("MCP initialize returned a missing or invalid protocolVersion");
        return false;
    }
    if !rpc::reset_deadline(peer, call_budget) || !rpc::send(peer, initialized_frame()) || !rpc::send(peer, request) || !rpc::reply(peer, 2, result) {
        let rc = rpc::fail_code(peer);
        if discovery { stage.append("tools/list"); } else { stage.append("tools/call"); }
        if rc == "timeout" {
            if discovery {
                reason.append("tools_list_failed");
                detail.append(str("MCP tools/list timed out after ", call_budget / 1000, "s"));
            } else {
                reason.append("call_timeout");
                detail.append(str("MCP tool call timed out after ", call_budget / 1000, "s; connector trust unchanged"));
            }
        } else if rc == "process_exited" {
            reason.append("process_exited");
            if discovery { detail.append("MCP server process exited unexpectedly during tools/list"); }
            else { detail.append("MCP server process exited unexpectedly during tool call"); }
        } else if rc == "cancelled" {
            reason.append("cancelled");
            detail.append("MCP request was cancelled");
        } else {
            if discovery {
                reason.append("tools_list_failed");
                detail.append("MCP tools/list failed with an error or invalid JSON-RPC response");
            } else {
                reason.append("transport_failed");
                detail.append("MCP tool call failed with a JSON-RPC error or invalid response");
            }
        }
        return false;
    }
    if result.len < 2 || result.len > 4194304 || result[0] != '{' {
        if discovery {
            stage.append("tools/list");
            reason.append("tools_list_failed");
            detail.append("MCP tools/list returned a non-object or oversized result");
        } else {
            stage.append("tools/call");
            reason.append("transport_failed");
            detail.append("MCP tool call returned a non-object or oversized result");
        }
        return false;
    }
    return true;
}

fn exchange(workspace: const u8[:], item: const connector::Declaration&, request: const u8[:], cancel: sync::CancelToken,
            timeout: i64, result: u8[>..]&, problem: u8[>..]&) -> bool {
    var reason: u8[>..] = [];
    var stage: u8[>..] = [];
    var detail: u8[>..] = [];
    let discovery = request[..] == list_frame()[..];
    if !exchange_detail(workspace, item, request, cancel, timeout, result, reason, stage, detail, discovery) {
        problem.append(status(item, stage[..], reason[..], code_retryable(reason[..])));
        return false;
    }
    return true;
}

fn discover_full(workspace: const u8[:], item: const connector::Declaration&, cancel: sync::CancelToken,
                 out: u8[>..]&, status_out: u8[>..]&, failure: u8[>..]&) -> i64 {
    if !item.enabled {
        status_out.append(server_status(item, "disabled", "admission", "", false, "MCP server is disabled by configuration", 0));
        return 0;
    }
    let boot_ms = startup_ms(item);
    var body: u8[>..] = [];
    var reason: u8[>..] = [];
    var stage: u8[>..] = [];
    var detail: u8[>..] = [];
    if !exchange_detail(workspace, item, list_frame(), cancel, boot_ms, body, reason, stage, detail, true) {
        let retryable = code_retryable(reason[..]);
        status_out.append(server_status(item, "degraded", stage[..], reason[..], retryable, detail[..], 0));
        failure.append(status(item, stage[..], reason[..], retryable));
        return -1;
    }
    var doc: json::Node[>..] = [];
    var text: u8[>..] = [];
    let root, err = json::parse(body, doc, text);
    let available = json::member(root, "tools");
    if err.len != 0 || !value::is_array(available) {
        let why = "MCP tools/list returned a response without a tools array";
        status_out.append(server_status(item, "degraded", "tools/list", "tools_list_failed", true, why, 0));
        failure.append(status(item, "tools/list", "tools_list_failed", true));
        return -1;
    }
    let base = out.len;
    var count = 0;
    var limit_hit = false;
    if available {
        json::each(available) { tool =>
            if !limit_hit {
                let name = value::text(tool, "name");
                let schema = json::member(tool, "inputSchema");
                var ok = name.len > 0 && name.len + item.name.len < 119 && value::is_object(schema);
                for c in name { if !ascii::is_alnum(c) && !contains("_.-", c) { ok = false; } }
                if ok {
                    let key = str("mcp__", item.name, "__", name);
                    let descriptor = str("{\"name\":", value::quoted(key)[..], ",\"description\":", value::quoted(value::text(tool, "description"))[..],
                        ",\"parameters\":", value::encode(schema)[..], "}");
                    if out.len + descriptor.len + 1 <= 262144 {
                        if out.len > base { out.push(','); }
                        out.append(descriptor[..]);
                        count++;
                    } else {
                        limit_hit = true;
                    }
                }
            }
        }
    }
    if limit_hit {
        out.resize(base, 0);
        let why = "MCP tool catalog exceeds the 256 KiB session catalog budget";
        status_out.append(server_status(item, "degraded", "tools/list", "catalog_limit", false, why, 0));
        failure.append(status(item, "tools/list", "catalog_limit", false));
        return -1;
    }
    status_out.append(server_status(item, "ready", "ready", "", false, "", count));
    return count;
}

fn discover_one(workspace: const u8[:], item: const connector::Declaration&, cancel: sync::CancelToken,
                 out: u8[>..]&, failure: u8[>..]&) -> i64 {
    var ignored_status: u8[>..] = [];
    return discover_full(workspace, item, cancel, out, ignored_status, failure);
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
        var reason: u8[>..] = [];
        var stage: u8[>..] = [];
        var detail: u8[>..] = [];
        if !exchange_detail(workspace, item, request, token, item.timeout * 1000, response, reason, stage, detail, false) {
            let code = failure_code(reason[..]);
            if code == "cancelled" {
                out.append("MCP call was cancelled by the user (reason_code=cancelled).");
            } else if code == "call_timeout" || code == "initialize_timeout" {
                out.append(str("MCP tool call timed out after ", item.timeout, "s; connector trust was not changed (reason_code="));
                out.append(code);
                out.append(").");
            } else if code == "process_exited" {
                out.append("MCP server process exited unexpectedly during the tool call (reason_code=process_exited).");
            } else if code == "trust_revoked" {
                out.append("MCP server trust is missing, revoked, or disabled; the tool was not executed (reason_code=trust_revoked).");
            } else {
                out.append("MCP tool call failed: ");
                out.append(detail[..]);
                out.append(" (reason_code=");
                out.append(code);
                out.append(").");
            }
            return false;
        }
        var doc: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let root, err = json::parse(response, doc, buf);
        if err.len > 0 || !value::is_object(root) {
            out.append("MCP tool call returned a malformed result payload (reason_code=transport_failed).");
            return false;
        }
        out.append(response[..]);
        return !value::flag(root, "isError");
    }
    out.append("Unknown MCP server");
    return false;
}
