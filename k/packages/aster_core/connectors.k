// Narrow parser for MCP process declarations. Unsupported properties are
// ineligible for execution. Bind every executable property to the trust digest.
namespace connector;
import std;
import json;
import crypto;
import .acl;
import .value;
import .connector_values;

struct Declaration {
    name: u8[] = "",
    command: u8[] = "",
    args: u8[] = "[]",
    timeout: i64 = 60,
    startup_timeout: i64 = 15,
    enabled: bool = true,
    host: bool = false,
    directory: u8[] = "",
    content: u8[] = "",
    binding: u64 = 0,
    url: u8[] = "",
    legacy: bool = false,
    headers: u8[] = "",
    environment: u8[] = "",
    header_map: u8[] = "{}",
    env_map: u8[] = "{}",
}

fn arguments(input: acl::Scanner&, out: u8[>..]&) -> bool {
    if acl::next(input).tag != '[' { return false; }
    out.push('[');
    var count = 0;
    loop {
        let token = acl::next(input);
        if token.tag == ']' { out.push(']'); return true; }
        if token.tag == ',' && count > 0 { continue; }
        if token.tag != 's' || count >= 128 { return false; }
        var arg: u8[>..] = [];
        if !acl::string_value(token, arg) || contains(arg[..], 0) || arg.len > 32768 { return false; }
        if count != 0 { out.push(','); }
        json::format_string(out, arg);
        if out.len > 65536 { return false; }
        count++;
    }
}

fn parse_detail(input: acl::Scanner&, name: const u8[:], host: bool, list: Declaration[>..]&, field_error: u8[>..]&) -> bool {
    if name.len == 0 || name.len > 128 || list.len >= 64 {
        field_error.append("name");
        return false;
    }
    for c in name { if !ascii::is_alnum(c) && !contains("_.-", c) { field_error.append("name"); return false; } }
    var program: u8[>..] = [];
    var args: u8[>..] = [];
    var transport: u8[>..] = [];
    var url: u8[>..] = [];
    var headers: u8[>..] = [];
    var environment: u8[>..] = [];
    var header_map: u8[>..] = [];
    var env_map: u8[>..] = [];
    var enabled = true;
    var timeout = 60;
    var startup = 15;
    var seen: u8[>..] = [];
    loop {
        let field = acl::next(input);
        if field.tag == '}' { break; }
        if field.tag == ',' { continue; }
        if field.tag != 'w' || acl::next(input).tag != '=' {
            field_error.append("declaration");
            return false;
        }
        let token = str(" ", field.raw, " ");
        if find(seen[..], token[..]) >= 0 { field_error.append(field.raw); return false; }
        seen.append(token[..]);
        if field.raw == "args" {
            if !arguments(input, args) { field_error.append("args"); return false; }
        } else if field.raw == "command" {
            if !acl::scalar(input, false, program) { field_error.append("command"); return false; }
        } else if field.raw == "transport" {
            if !acl::scalar(input, false, transport) { field_error.append("transport"); return false; }
        } else if field.raw == "url" {
            if !acl::scalar(input, host, url) { field_error.append("url"); return false; }
        } else if field.raw == "headers" {
            if !acl_pairs(input, host, header_map, headers, true) { field_error.append("headers"); return false; }
        } else if field.raw == "env" {
            if !acl_pairs(input, host, env_map, environment, false) { field_error.append("env"); return false; }
        } else if field.raw == "enabled" {
            let value = acl::next(input);
            if value.raw != "false" && value.raw != "true" { field_error.append("enabled"); return false; }
            enabled = value.raw == "true";
        } else if field.raw == "tool_timeout_secs" {
            var encoded: u8[>..] = [];
            if !acl::scalar(input, false, encoded) { field_error.append("tool_timeout_secs"); return false; }
            let seconds, ok = parse_int(encoded);
            if !ok || seconds < 1 || seconds > 3600 { field_error.append("tool_timeout_secs"); return false; }
            timeout = seconds;
        } else if field.raw == "startup_timeout_secs" {
            var encoded: u8[>..] = [];
            if !acl::scalar(input, false, encoded) { field_error.append("startup_timeout_secs"); return false; }
            let seconds, ok = parse_int(encoded);
            if !ok || seconds < 1 || seconds > 120 { field_error.append("startup_timeout_secs"); return false; }
            startup = seconds;
        } else { field_error.append(field.raw); return false; }
    }
    if transport[..] == "stdio" {
        if program.len == 0 || program.len > 4096 || url.len > 0 || headers.len > 0 { field_error.append("command"); return false; }
    } else {
        if (transport[..] != "http" && transport[..] != "streamable-http" && transport[..] != "streamable_http") ||
            !target(url) || program.len > 0 || args.len > 0 || environment.len > 0 { field_error.append("transport"); return false; }
    }
    if header_map.len == 0 { header_map.append("{}"); }
    if env_map.len == 0 { env_map.append("{}"); }
    for c in program { if c < 32 || c == 127 { field_error.append("command"); return false; } }
    if args.len == 0 { args.append("[]"); }
    for item in list { if item.name == name { field_error.append("name"); return false; } }
    list.push(Declaration { name: name, command: program[..], args: args[..], timeout: timeout, startup_timeout: startup,
        enabled: enabled, host: host,
        url: url[..], legacy: transport[..] == "http", headers: headers[..], environment: environment[..],
        header_map: header_map[..], env_map: env_map[..], .. });
    return true;
}

fn parse(input: acl::Scanner&, name: const u8[:], host: bool, list: Declaration[>..]&) -> bool {
    var ignored: u8[>..] = [];
    return parse_detail(input, name, host, list, ignored);
}

fn digest(workspace: const u8[:], item: const Declaration&) -> u8[>..] {
    let transport = if item.url.len > 0 {
        str("{\"headers\":", item.header_map, ",\"type\":\"", if item.legacy { "http" } else { "streamable-http" },
            "\",\"url\":", value::quoted(item.url)[..], "}")
    } else {
        str("{\"args\":", item.args, ",\"command\":", value::quoted(item.command)[..], ",\"type\":\"stdio\"}")
    };
    let canonical = str("aster.code.workspace-mcp-trust.v1\0", workspace, "\0{\"enabled\":", item.enabled,
        ",\"env\":", item.env_map, ",\"name\":", value::quoted(item.name)[..], ",\"tool_timeout_secs\":", item.timeout,
        ",\"transport\":", transport[..], "}");
    var hash: u8[>..] = [];
    crypto::sha256_hex(canonical, hash);
    return hash;
}

fn argv(item: const Declaration&, out: u8[>..]&) -> bool {
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let args, err = json::parse(item.args, nodes, buf);
    guard args else { return false; }
    if err.len != 0 || !value::is_array(args) { return false; }
    out.append(item.command);
    out.push(0);
    json::each(args) { arg =>
        let value, ok = json::as_string(arg);
        if !ok || value.len == 0 || contains(value, 0) { return false; }
        out.append(value);
        out.push(0);
    }
    out.push(0);
    return true;
}

fn session(entries: json::Node?, out: Declaration[>..]&) -> bool {
    if !entries { return true; }
    if !value::is_array(entries) { return false; }
    json::each(entries) { source =>
        let name = value::text(source, "name");
        let kind = value::text(source, "type");
        let meta = json::member(source, "_meta");
        if meta && !value::is_object(meta) { return false; }
        let ttl = if json::member(meta, "aster/toolTimeoutSecs") { value::number(meta, "aster/toolTimeoutSecs", -1) } else { 60 };
        let startup = if json::member(meta, "aster/startupTimeoutSecs") { value::number(meta, "aster/startupTimeoutSecs", -1) } else { 15 };
        if !identifier(name) || out.len >= 64 || ttl < 1 || ttl > 3600 || startup < 1 || startup > 120 { return false; }
        for prev in out { if prev.name == name { return false; } }
        var raw: u8[>..] = [];
        var fields: u8[>..] = [];
        if kind == "http" || kind == "sse" {
            let url = value::text(source, "url");
            if !value::fields(source, " name type url headers _meta ") || !target(url) ||
                !client_pairs(json::member(source, "headers"), fields, raw, true) { return false; }
            out.push(Declaration { name: name, timeout: ttl, startup_timeout: startup, host: true, url: url, legacy: kind == "sse",
                    headers: raw[..], header_map: fields[..], .. });
        } else {
            if (kind != "" && kind != "stdio") || !value::fields(source, " name type command args env _meta ") { return false; }
            let command = value::text(source, "command");
            if command.len == 0 || command.len > 4096 || !client_pairs(json::member(source, "env"), fields, raw, false) { return false; }
            for ch in command { if ch < 32 || ch == 127 { return false; } }
            let args = json::member(source, "args");
            if args {
                if !value::is_array(args) { return false; }
                var count = 0;
                json::each(args) { arg =>
                    let text, typed = json::as_string(arg);
                    count++;
                    if count > 128 || !typed || text.len == 0 || text.len > 32768 || contains(text, 0) { return false; }
                }
            }
            let encoded = if args { value::encode(args) } else { str("[]") };
            if encoded.len > 65536 { return false; }
            out.push(Declaration { name: name, command: command, args: encoded[..], timeout: ttl, startup_timeout: startup, host: true,
                environment: raw[..], env_map: fields[..], .. });
        }
    }
    return true;
}
