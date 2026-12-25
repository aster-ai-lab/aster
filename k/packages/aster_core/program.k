namespace programs;
import std;
import json;
import text.unicode;
import .value;
import .turn;
import .catalog;
import .workspace;
import .executor;
import .plugins;
import .config;
import .store;
import .policy;

root struct Script {
    src: u8[>..] = [],
    inputs: u8[>..] = [],
    allowed: u8[>..] = [],
    readonly: bool = false,
    deadline: i64 = 30000,
    calls: i64 = 20,
    budget: i64 = 65536,
}

fn word(c: u8) -> bool { return ascii::is_alnum(c) || c == '_' || c == '$' || c >= 128; }

fn spaces(s: const u8[:], start: i64) -> i64 {
    var i = start;
    while i < s.len {
        if s[i] <= 32 { i++; }
        else if starts_with(s[i..], "//") {
            while i < s.len && s[i] != '\r' && s[i] != '\n' { i++; }
        } else if starts_with(s[i..], "/*") {
            let end = find(s[i + 2..], "*/");
            if end < 0 { return s.len; }
            i += end + 4;
        } else { break; }
    }
    return i;
}

// Friendly diagnostics before compilation. The actual boundary is the VM
// without native modules and the parent's allowlist, not source scanning.
fn preflight(source: const u8[:], clean: u8[>..]&, error: u8[>..]&) -> bool {
    if source.len == 0 || source.len > 196608 || !tools::valid_text(source) || contains(source, 0) {
        error.append("Missing, invalid or oversized program script source");
        return false;
    }
    var templates: i64[>..] = [];
    var braces = 0;
    var quoted: u8 = 0;
    var entry = false;
    var remove_start = -1;
    var remove_end = -1;
    var position = 0;
    var prior: u8 = 0;
    var global = false;
    var context = false;
    var regexp = true;
    var in_range = false;
    while position < source.len {
        if quoted != 0 {
            let c = source[position];
            position++;
            if c == '\\' { position++; continue; }
            if quoted == '/' && c == '[' { in_range = true; }
            if quoted == '/' && c == ']' { in_range = false; }
            if c == quoted && !in_range { quoted = 0; regexp = false; prior = c; }
            else if quoted == 96 && c == '$' && position < source.len && source[position] == '{' {
                templates.push(braces);
                position++;
                braces++;
                quoted = 0;
                prior = '{';
                regexp = true;
            }
            continue;
        }
        position = spaces(source, position);
        if position == source.len { break; }
        let start = position;
        let c = source[position];
        position++;
        if c == '"' || c == '\'' || c == 96 || (regexp && c == '/') { quoted = c; continue; }
        if c == '{' { braces++; }
        if c == '}' {
            braces--;
            if templates.len > 0 && templates[templates.len - 1] == braces {
                templates.resize(templates.len - 1, 0);
                quoted = 96;
            }
        }
        if !word(c) {
            if c != '.' && c != ')' && c != '?' { global = false; context = false; }
            prior = c;
            regexp = contains("({[,:;!?=+-*%&|<>", c);
            continue;
        }
        while position < source.len && word(source[position]) { position++; }
        let name = source[start..position];
        let next = spaces(source, position);
        if name == "export" && prior != '.' && starts_with(source[next..], "default") {
            remove_start = start;
            remove_end = spaces(source, next + 7);
        }
        if name == "function" && starts_with(source[next..], "run") {
            let paren = spaces(source, next + 3);
            if paren < source.len && source[paren] == '(' { entry = true; }
        }
        var after = next;
        while after < source.len && source[after] == ')' { after = spaces(source, after + 1); }
        let call = after < source.len && source[after] == '(';
        if prior != '.' && name == "import" && (next == source.len || source[next] != ':') {
            error.append("imports are not allowed inside PTC scripts");
            return false;
        }
        if call && (prior != '.' || global) && (name == "eval" || name == "Function" || name == "WebSocket" ||
            name == "Worker" || name == "fetch") {
            format(error, name, " is not allowed inside PTC scripts");
            return false;
        }
        if call && prior == '.' && context && name == "web_fetch" {
            error.append("ctx.web_fetch is undefined. Use ctx.tools.web_fetch({url}) instead.");
            return false;
        }
        global = name == "globalThis";
        context = name == "ctx";
        regexp = name == "return" || name == "case" || name == "throw" || name == "await";
        prior = c;
    }
    if !entry { error.append("PTC script must define async function run(ctx, inputs)"); return false; }
    if remove_start >= 0 { clean.append(source[..remove_start]); clean.append(source[remove_end..]); }
    else { clean.append(source); }
    return true;
}

fn template_job(args: json::Node?, task: Script&) -> bool {
    let name = value::text(args, "name");
    let inputs = json::member(args, "inputs");
    let base = value::text(inputs, "path");
    let path = value::quoted(if base.len > 0 { base } else { "." });
    format(task.inputs, "{\"name\":", value::quoted(name)[..], ",\"steps\":[");
    if name == "program_code_search" {
        let query = value::text(inputs, "query");
        if query.len == 0 { return false; }
        let glob = value::text(inputs, "glob");
        format(task.inputs, "{\"label\":\"search_code\",\"tool\":\"search\",\"args\":{\"mode\":\"grep\",\"context\":2,\"path\":", path[..],
            ",\"query\":", value::quoted(query)[..], ",\"include\":", value::quoted(if glob.len > 0 { glob } else { "*" })[..], "}}");
        task.allowed.append("search\n");
    } else if name == "program_repo_map" {
        format(task.inputs, "{\"label\":\"list_root\",\"tool\":\"ls\",\"args\":{\"path\":", path[..], "}}");
        for pattern in ["Cargo.toml", "package.json", "pyproject.toml", "go.mod", "README.md", "AGENTS.md"] {
            format(task.inputs, ",{\"label\":\"find_", pattern, "\",\"tool\":\"search\",\"args\":{\"mode\":\"glob\",\"path\":", path[..], ",\"query\":\"", pattern, "\"}}");
        }
        task.allowed.append("ls\nsearch\n");
    } else { return false; }
    task.inputs.append("]}");
    task.src.append("""
async function run(ctx, data) {
        const steps=[];
        for (const s of data.steps) {
            const result=await ctx.tool(s.tool,s.args);
            if (result.exitCode!==0) throw new Error("Template step "+s.tool+" failed: "+result.output);
            steps.push({label:s.label,...result});
        }
        return {summary:"Template "+data.name+" completed.",steps};
    }
""");
    task.readonly = true;
    return true;
}

fn listed(s: const Script&, name: const u8[:]) -> bool {
    if name.len == 0 || name.len > 128 || !config::clean(name) { return false; }
    if s.allowed.len == 0 { return true; }
    for entry in split(s.allowed[..], '\n') {
        if entry == name { return true; }
    }
    return false;
}

fn permitted(s: const Script&, name: const u8[:], args: json::Node?) -> bool {
    if name == "program" || name == "dynamic_workflow" || name == "parallel_task" || name == "batch" ||
        !value::is_object(args) { return false; }
    if name == "task" {
        let tasks = json::member(args, "tasks");
        guard tasks else { return false; }
        let first = tasks.first;
        if !value::is_array(tasks) || !first || first.next { return false; }
    }
    if listed(s, name) { return true; }
    let mode = value::text(args, "mode");
    return name == "search" && (mode == "glob" || mode == "grep" || mode == "bm25" ||
        mode == "hybrid" || mode == "semantic") && listed(s, mode);
}

fn prepare(run: const agent::Run&, args: json::Node?, task: Script&, error: u8[>..]&) -> bool {
    let limits = json::member(args, "limits");
    let input = json::member(args, "inputs");
    if (limits && !value::is_object(limits)) || (input && !value::is_object(input)) { return false; }
    let kind = value::text(args, "type");
    task.allowed.push('\n');
    if kind == "template" {
        if !template_job(args, task) { error.append("Unknown template or missing inputs"); return false; }
    } else if kind == "script" {
        if json::member(args, "language") && value::text(args, "language") != "javascript" {
            error.append("Unsupported script language");
            return false;
        }
        let allow = json::member(args, "allowed_tools");
        if allow {
            if !value::is_array(allow) { return false; }
            task.readonly = if allow.first { true } else { false };
            json::each(allow) { item =>
                let name, ok = json::as_string(item);
                if !ok || name.len == 0 || name.len > 128 || !config::clean(name) { return false; }
                if (tools::action(name) != 0 && name != "glob" && name != "grep" && name != "bm25") ||
                    tools::elicitation(name) || name == "update_plan" || plugin::tool(run.surfaces, name) >= 0 { task.readonly = false; }
                task.allowed.append(name);
                task.allowed.push('\n');
            }
        } else { task.allowed.clear(); }
        if input { value::write(task.inputs, input); } else { task.inputs.append("{}"); }
        if json::member(args, "source") {
            if !preflight(value::text(args, "source"), task.src, error) { return false; }
        } else {
            let path = value::text(args, "path");
            var file: u8[>..] = [];
            var code: u8[>..] = [];
            if (!ends_with(path, ".js") && !ends_with(path, ".mjs")) ||
                !tools::resolve_for(run, path, false, file, false, true) || tools::read_blocked(run, file) ||
                !store::read_bounded(file, 196608, code) {
                error.append("Program requires source or a readable .js or .mjs workspace path");
                return false;
            }
            if !preflight(code, task.src, error) { return false; }
        }
    } else { error.append("Program type must be script or template"); return false; }
    if listed(task, "task") { task.deadline = 600000; }
    if json::member(limits, "timeoutMs") { task.deadline = value::number(limits, "timeoutMs"); }
    if json::member(limits, "maxToolCalls") { task.calls = value::number(limits, "maxToolCalls"); }
    if json::member(limits, "maxOutputBytes") { task.budget = value::number(limits, "maxOutputBytes"); }
    if task.deadline < 1 || task.deadline > 3600000 || task.calls < 1 || task.calls > 10000 ||
        task.budget < 1 || task.budget > 1048576 {
        error.append("Program limits exceed the host bounds");
        return false;
    }
    return true;
}

// Recover only anchored lines. A footer-looking line in user data still
// has an anchor and must be retained. Never pass a continuation as data.
fn read_payload(raw: const u8[:], text: u8[>..]&) -> i64 {
    var i = 0;
    var count = 0;
    while i + 7 <= raw.len && raw[i + 6] == '\t' {
        let label, ok = parse_int(trim(raw[i..i + 6]));
        if !ok || label < 1 { break; }
        let tail = find(raw[i + 7..], "\n");
        let end = if tail < 0 { raw.len } else { i + 8 + tail };
        text.append(raw[i + 7..end]);
        i = end;
        count++;
    }
    return count;
}

fn outcome(name: const u8[:], code: i64, output: const u8[:], budget: i64, receipt: u8[>..]&, count: i64) -> u8[>..] {
    let data = unicode::truncate_utf8(output, budget);
    let lost = output.len - data.len;
    var payload: u8[>..] = [];
    let lines = if name == "read" && code == 0 { read_payload(data, payload) } else { 0 };
    var body = str("{\"name\":", value::quoted(name)[..], ",\"output\":", value::quoted(data)[..], ",\"text\":");
    if lines > 0 { json::format_string(body, payload); } else { body.append("null"); }
    format(body, ",\"exitCode\":", code, ",\"truncated\":", lost > 0, ",\"originalOutputBytes\":", output.len,
        ",\"discardedBytes\":", lost, ",\"metadata\":{\"exit_code\":", code);
    if name == "read" { format(body, ",\"range\":{\"returned_lines\":", lines, "}"); }
    body.append("}}");
    format(receipt, "\n", count, ". ", name, " (", if code == 0 { "ok" } else { "failed" }, ", exit_code=",
        code, ", output_bytes=", data.len, ")");
    return body;
}

fn bound(data: const u8[:], limit: i64, out: u8[>..]&) {
    let marker = "\n[output truncated]";
    if data.len <= limit { out.append(data); }
    else if limit <= marker.len { out.append(marker[..limit]); }
    else { out.append(unicode::truncate_utf8(data, limit - marker.len)); out.append(marker); }
}

fn rendered(frame: json::Node?, count: i64, receipts: const u8[:], limit: i64, out: u8[>..]&) -> bool {
    let result = json::member(frame, "result");
    if !result { out.append("Missing script result"); return false; }
    let summary = value::text(result, "summary");
    var text = str("Program script completed.");
    if summary.len > 0 { format(text, "\n", summary); }
    format(text, "\n\nTool calls: ", count, receipts, "\n\nResult:\n");
    value::write(text, result);
    bound(text, limit, out);
    return true;
}
