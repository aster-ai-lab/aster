namespace mcp_cli;
import std;
import os;
import sync;
import json;
import aster_http;
import aster_json;
import aster_core.config_paths;
import aster_core.mcp;
import aster_core.mcp_http;
import aster_core.connectors;
import aster_core.gemini;
import aster_core.anthropic;
import .mcp_config;

// Streamable HTTP discovers protocol support first. A method-not-found
// response means continue with the legacy initialize exchange.
// Return 1 when discovery is understood, 0 when the endpoint requires the
// regular initialize exchange, and -1 for an unreachable or invalid endpoint.
fn remote_probe(item: const connector::Declaration&, token: sync::CancelToken) -> i64 {
    var stream = agent_http::Stream { .. };
    var headers: u8[>..] = [];
    let until = clock_ns() + 5000000000;
    let frame = """{"jsonrpc":"2.0","id":0,"method":"server/discover","params":{}}""";
    let status = bridge_http::open("POST", item.url, item.headers, frame, "", "", token, until, stream, headers);
    if status <= 0 { return -1; }
    defer agent_http::stream_close(stream);
    // Some MCP servers reject discovery until a session exists. Preserve the
    // normal initialize fallback for those endpoint-level responses while
    // keeping authentication and server failures visible to doctor.
    if status == 400 || status == 404 || status == 405 { return 0; }
    if status < 200 || status >= 300 { return -1; }
    var raw: u8[>..] = [];
    var buf: u8[8192] = [0; 8192];
    loop {
        let left = bridge_http::remaining(until);
        if left == 0 { return -1; }
        let n = agent_http::stream_read(stream, buf[..], left);
        if n == 0 { break; }
        if n < 0 || raw.len + n > 1048576 { return -1; }
        raw.append(buf[..n]);
    }
    var doc: json::Node[>..] = [];
    var text: u8[>..] = [];
    let root, err = json::parse(raw, doc, text);
    if err.len != 0 || value::text(root, "jsonrpc") != "2.0" || value::number(root, "id", -1) != 0 { return -1; }
    if value::is_object(json::member(root, "result")) { return 1; }
    return if value::number(json::member(root, "error"), "code") == -32601 { 0 } else { -1 };
}

fn probe(work: const u8[:], item: const connector::Declaration&) -> i64 {
    if !mcp::allowed(work, item) { return -2; }
    var token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    if item.url.len > 0 && !item.legacy && remote_probe(item, token) < 0 { return -1; }
    var tools: u8[>..] = [];
    var failure: u8[>..] = [];
    return mcp::discover_one(work, item, token, tools, failure);
}

fn diagnose(work: const u8[:], user: const u8[:], count: i64, items: const Server[:], disabled: const u8[:], name: const u8[:], machine: bool) -> i32 {
    var good = 0;
    var bad = 0;
    var report = str("{\"sources\":[");
    if !machine { print("\nMCP Doctor\n\n  Config sources"); }
    for label, i in ["~/.aster/config.toml", "~/.claude.json", ".mcp.json"] {
        let file = if i == 0 { str(user) } else if i == 1 { config::join_path(config::home(), ".claude.json") } else { config::join_path(work, label) };
        let found = stat_kind(file, false) != 0;
        if i > 0 { report.push(','); }
        format(report, "{\"path\":", value::quoted(label)[..], ",\"status\":{");
        if !found { report.append("\"status\":\"not_found\""); }
        else if i == 0 { format(report, "\"status\":\"found\",\"server_count\":", count); }
        else { report.append("\"status\":\"unsupported\""); }
        report.append("}}");
        if !machine {
            let status = if !found { str("not found") } else if i == 0 { str(count, if count == 1 { " server" } else { " servers" }) } else { str("unsupported") };
            print("    ", label, "                                        "[label.len..], " ", status[..]);
        }
    }
    report.append("],\"servers\":[");
    for entry, i in items {
        let item: const connector::Declaration& = entry.declaration;
        if lookup(items, item.name) != i || !item.enabled || disabled_name(disabled, item.name) ||
            (name.len > 0 && item.name != name) { continue; }
        let transport = if item.legacy { "sse" } else if item.url.len > 0 { "http" } else { "stdio" };
        let n = probe(work, item);
        let detail = if n >= 0 { str(n, if n == 1 { " tool" } else { " tools" }) } else if n == -2 { str("workspace MCP server is not trusted") } else { str("handshake failed") };
        if good + bad > 0 { report.push(','); }
        format(report, "{\"name\":", value::quoted(item.name)[..], ",\"transport\":\"", transport,
            "\",\"target\":", value::quoted(entry.target)[..], ",\"source\":\"config\",\"checks\":[{\"label\":\"",
            if n >= 0 { "tools/list" } else { "handshake failed" }, "\",\"passed\":", if n >= 0 { "true" } else { "false" },
            ",\"detail\":", value::quoted(detail)[..], "}],\"healthy\":", if n >= 0 { "true" } else { "false" }, "}");
        if !machine { print("\n  ", item.name, " (", transport, ": ", entry.target, ")\n    ", if n >= 0 { "✓ " } else { "✗ " }, detail[..]); }
        if n >= 0 { good++; } else { bad++; }
    }
    if good + bad == 0 && name.len != 0 { write_stderr(str("MCP server '", name, "' not found.\n")); return 1; }
    format(report, "],\"healthy_count\":", good, ",\"failing_count\":", bad, "}");
    if machine { print_json(report); }
    else { print("\nFound ", good, " healthy, ", bad, " failing. Run `aster mcp doctor --json` for full diagnostics.\n"); }
    return if bad > 0 { 1 } else { 0 };
}
