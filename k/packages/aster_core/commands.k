namespace commands;
import std;
import json;
import crypto;
import .catalog;
import .store;
import .value;

const GOAL = """{"name":"goal","description":"Set, pause, resume, or clear a durable goal","input":{"hint":"<objective> | status | pause | resume | clear"}}""";
const MEMORY = """{"name":"memory","description":"Inspect and manage stored memories","input":{"hint":"remember <text> | list [query] | next <cursor> [query] | read <id> | delete <id> <revision>"}}""";
const FLUSH = """{"name":"flush","description":"Save this session's memory to disk now","input":null}""";
const DREAM = """{"name":"dream","description":"Consolidate memory now (merge observations into topics)","input":null}""";
const TASKS = """{"name":"tasks","description":"Inspect background tasks or stop a task","input":{"hint":"[stop <task-id>]"}}""";

fn global() -> u8[>..] {
    return str("[", GOAL, ",", MEMORY, ",", FLUSH, ",", DREAM, ",", TASKS, "]");
}

fn session(loops: bool = false, flows: bool = false, media: bool = false) -> u8[>..] {
    return str("[",
        """{"name":"clear","description":"Clear model context and keep saved chat history","input":null},""",
        """{"name":"compact","description":"Manually trigger context compaction","input":null},""",
        """{"name":"cost","description":"Show token usage and estimated cost","input":null},""",
        DREAM, ",", FLUSH, ",", GOAL, ",",
        """{"name":"help","description":"List available commands","input":null},""",
        """{"name":"history","description":"Show conversation stats","input":null},""",
        """{"name":"mcp","description":"List connected MCP servers and their tools","input":null},""",
        if media { """{"name":"imagine","description":"Generate an image with image_gen","input":{"hint":"<description>"}},{"name":"imagine-video","description":"Generate a video with image_to_video","input":{"hint":"[image URL] <description>"}},""" } else { "" },
        if flows { """{"name":"workflow","description":"Launch and manage session workflows","input":{"hint":"<name> [args] | runs | pause | resume | stop | save"}},""" } else { "" },
        if loops { """{"name":"loop","description":"Run a recurring prompt in an isolated task","input":{"hint":"[interval] <prompt> | list | cancel <id>"} },""" } else { "" },
        MEMORY, ",",
        """{"name":"model","description":"Show or switch the current model","input":{"hint":"/model [provider/model]"}},""",
        TASKS, ",",
        """{"name":"tools","description":"List registered tools","input":null}]""");
}

fn help(loops: bool = false, flows: bool = false, media: bool = false) -> u8[>..] {
    let catalog = session(loops, flows, media);
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let entries, err = json::parse(catalog, nodes, decoded);
    if err.len != 0 { return str(""); }
    guard entries else { return str(""); }
    var out = str("Available commands:");
    json::each(entries) { entry =>
        let name = value::text(entry, "name");
        let description = value::text(entry, "description");
        let hint = value::text(json::member(entry, "input"), "hint");
        if name.len == 0 || description.len == 0 { return str(""); }
        let prefix = str("/", name);
        if hint.len > 0 && starts_with(hint, prefix[..]) {
            format(out, "\n  ", hint, " - ", description);
        } else if hint.len > 0 {
            format(out, "\n  /", name, " ", hint, " - ", description);
        } else {
            format(out, "\n  /", name, " - ", description);
        }
    }
    return out;
}

// Only the first token determines whether a prompt is a slash command.
// A pasted absolute path can contain whitespace after the second separator.
fn parts(text: const u8[:]) -> const u8[:], const u8[:] {
    let input = trim(text);
    for c, i in input {
        if is_space(c) { return input[..i], trim(input[i..]); }
    }
    return input, "";
}

fn local(name: const u8[:]) -> bool {
    return name.len > 1 && name[0] == '/' && !contains(name[1..], '/');
}

struct Name {
    text: u8[..128] = "",
    server: u8[..128] = "",
}

fn group(out: u8[>..]&, title: const u8[:], names: const Name[:]) {
    if names.len == 0 { return; }
    format(out, "\n\n", title, " (", names.len, "):");
    var order: i64[>..] = [];
    for _, i in names { order.push(i); }
    sort(order[..]) { a,b => compare(names[a].text, names[b].text) < 0 }
    for index in order { format(out, "\n  • ", names[index].text); }
}

fn listing(items: const u8[:], servers: bool) -> u8[>..] {
    var builtin: Name[>..] = [];
    var remote: Name[>..] = [];
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(items, nodes, decoded);
    guard root else { return str(""); }
    if err.len != 0 { return str(""); }
    json::each(root) { item =>
        let name = value::text(item, "name");
        if name.len > 128 { return str(""); }
        var item_name = Name { .. };
        if starts_with(name, "mcp__") {
            let server, tool, valid = split_once(name[5..], "__");
            if !servers || valid {
                let display = if servers { tool } else { name };
                item_name.text.append(display);
                item_name.server.append(server);
                remote.push(item_name);
            }
        } else if !servers {
            item_name.text.append(name);
            builtin.push(item_name);
        }
    }
    if !servers {
        if builtin.len + remote.len == 0 { return str("No tools registered."); }
        var tools = str("Tools: ", builtin.len + remote.len, " total");
        group(tools, "Builtin", builtin);
        group(tools, "MCP", remote);
        return tools;
    }
    if remote.len == 0 { return str("No MCP servers connected."); }
    var order: i64[>..] = [];
    for _, i in remote { order.push(i); }
    sort(order[..]) { a,b =>
        compare(remote[a].server, remote[b].server) < 0 ||
        (remote[a].server[..] == remote[b].server[..] && compare(remote[a].text, remote[b].text) < 0)
    }
    var details: u8[>..] = [];
    var count = 0;
    var i = 0;
    while i < remote.len {
        let server = remote[order[i]].server[..];
        var end = i + 1;
        while end < remote.len && remote[order[end]].server[..] == server { end++; }
        count++;
        format(details, "\n  ", server, " (", end - i, " tools)");
        while i < end { format(details, "\n    • ", remote[order[i]].text); i++; }
    }
    return str("MCP: ", count, " server(s), ", remote.len, " tool(s)\n", details[..]);
}

fn tools_list(mode: i64, remote: const u8[:] = "", host: tools::HostFeatures = tools::HostFeatures { .. }) -> u8[>..] {
    let raw = str("[", tools::schemas(true, false, mode, remote, host)[..], "]");
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(raw, nodes, decoded);
    guard root else { return str("[]"); }
    if err.len != 0 { return str("[]"); }
    var out = str("[");
    json::each(root) { item =>
        if out.len > 1 { out.push(','); }
        format(out, "{\"name\":", value::quoted(value::text(item, "name"))[..], ",\"description\":", value::quoted(value::text(item, "description"))[..],
            ",\"parameters\":", value::encode(json::member(item, "parameters"))[..], "}");
    }
    out.push(']');
    return out;
}

const TOOLING = "aster.acp.session-tooling.v1";
const TRANSCRIPT = "aster.acp.session-transcript-page.v1";

fn tooling(id: const u8[:], mode: i64, operation: const u8[:] = "", remote: const u8[:] = "", host: tools::HostFeatures = tools::HostFeatures { .. }) -> u8[>..] {
    let catalog = tools_list(mode, remote, host);
    var digest = str("sha256:");
    crypto::sha256_hex(catalog, digest);
    var out = str("{\"schema\":\"", TOOLING, "\",\"sessionId\":", value::quoted(id)[..]);
    if operation.len > 0 { format(out, ",\"operationId\":", value::quoted(operation)[..]); }
    format(out, ",\"tools\":", catalog[..], ",\"capabilityStamp\":{\"generation\":0,\"digest\":\"", digest[..], "\"},\"capabilities\":[],\"unavailable\":[]}");
    return out;
}

fn counts(history: const u8[:]) -> i64, i64 {
    let raw = str("[", history, "]");
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let messages, err = json::parse(raw, nodes, decoded);
    guard messages else { return 0, 0; }
    if err.len > 0 { return 0, 0; }
    var turns = 0;
    var count = 0;
    json::each(messages) { m =>
        if value::text(m, "role") == "user" { turns++; }
        count++;
    }
    return turns, count;
}

fn recognized(command: const u8[:]) -> bool {
    if !starts_with(command, "/") { return false; }
    let all = session();
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let entries, err = json::parse(all, nodes, strings);
    if err.len != 0 { return false; }
    guard entries else { return false; }
    json::each(entries) { entry =>
        if value::text(entry, "name") == command[1..] { return true; }
    }
    return false;
}
