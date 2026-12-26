// Read the user and ancestor layers, but edit exactly one declaration file.
// Values in env.acl are data, never expressions to evaluate against this process.
namespace envcommand;
import std;
import os;
import path;
import json;
import text.unicode;
import aster_core.acl;
import aster_core.config_paths;
import aster_core.store_files;
import aster_json;

const MAX_FILE = 1048576;
const LIMIT_ERROR = "environment declaration exceeds 1048576 bytes";
const VERSION_COUNT = "tool requires between 1 and 10000 version requests";

struct Span { start: i64, end: i64 }
struct Entry {
    tool: bool,
    layer: i64,
    name: Span,
    first: i64,
    count: i64,
    removed: bool = false,
}

root struct Declarations {
    entries: Entry[>..] = [],
    data: u8[>..] = [],
    values: Span[>..] = [],
    layer: i64 = 0,
}

enum Format { Text, Json, Acl }

fn run(start: i32, help_only: bool) -> i32 {
    var i = start as i64;
    var action: u8[>..] = [];
    if i < arg_count() { arg(i, action); i++; }
    // Both "help env set" and "env help set" must stop before parsing assignments.
    if help_only || action[..] == "help" {
        if !help_only {
            action.clear();
            if i < arg_count() { arg(i, action); i++; }
        }
        if i < arg_count() {
            var extra: u8[>..] = [];
            arg(i, extra);
            return invalid(str("unexpected argument '", extra[..], "' found"), "aster env [OPTIONS] <COMMAND>");
        }
        return help(action);
    }
    if action.len == 0 || action[..] == "-h" || action[..] == "--help" {
        return help("", action.len == 0);
    }
    let show = action[..] == "show";
    let set = action[..] == "set";
    if !show && !set && action[..] != "unset" {
        return invalid(str("unrecognized subcommand '", action[..], "'"), "aster env [OPTIONS] <COMMAND>");
    }
    let operand = if show { "" } else if set { " <ASSIGNMENT>" } else { " <NAME>" };
    let syntax = str("aster env ", action[..], " [OPTIONS]", operand);
    var user = false;
    var json_output = false;
    var literal = false;
    var supplied = false;
    var input: u8[>..] = [];
    while i < arg_count() {
        var token: u8[>..] = [];
        arg(i, token);
        i++;
        if !literal && token[..] == "--" { literal = true; continue; }
        if !literal && (token[..] == "--help" || token[..] == "-h") { return help(action); }
        if !literal && (token[..] == "--json" || (!show && token[..] == "--global")) {
            let flag = token[..] == "--json";
            if (flag && json_output) || (!flag && user) {
                return invalid(str("the argument '", token[..], "' cannot be used multiple times"), syntax);
            }
            if flag { json_output = true; } else { user = true; }
            continue;
        }
        if show || supplied || (!literal && token.len > 1 && token[0] == '-') {
            return invalid(str("unexpected argument '", token[..], "' found"), syntax);
        }
        input.append(token[..]);
        supplied = true;
    }
    if !show && !supplied {
        return invalid(str("the following required arguments were not provided:\n ", operand),
            str("aster env ", action[..], if user { " --global" } else { "" },
                if json_output { " --json" } else { "" }, operand));
    }
    if !unicode::valid_utf8(input) { return problem("expected UTF-8 arguments"); }
    let split = if set { find(input, "=") } else { input.len };
    if split < 0 { return problem(str("expected NAME=value, got ", input[..])); }
    if set && split == 0 { return problem("empty environment variable name"); }
    var project: u8[>..] = [];
    if !cwd(project) { return problem("current directory"); }
    let home = store::product_home();
    let tools = config::join_path(home, "tools");
    if !os::make_dir_all(tools) || stat_kind(tools, false) != 2 { return problem("cannot open tool store"); }
    let local = config::join_path(project, ".aster/env.acl");
    let global_file = config::join_path(home, "env.acl");
    var doc = Declarations { .. };
    if show {
        if !read(doc, global_file) || !ancestors(doc, project) || !merge(doc) { return 1; }
        var out: u8[>..] = [];
        if json_output {
            out.append("{\n  \"tools\": ");
            render(doc, true, .Json, out);
            out.append(",\n  \"vars\": ");
            render(doc, false, .Json, out);
            format(out, ",\n  \"project\": ", value::quoted(local)[..], ",\n  \"user\": ", value::quoted(global_file)[..], "\n}\n");
        } else {
            render(doc, true, .Text, out);
            render(doc, false, .Text, out);
        }
        write_stdout(out);
        return 0;
    }
    let file = if user { global_file[..] } else { local[..] };
    let name = input[..split];
    let data = if set { input[split+1..] } else { "" };
    if !edit(doc, file, set, name, data) { return 1; }
    if !json_output { print(if set { "Set " } else { "Unset " }, name, " in ", file, "."); }
    else if set {
        print("{\"name\":", value::quoted(name)[..], ",\"value\":", value::quoted(data)[..],
            ",\"path\":", value::quoted(file)[..], "}");
    } else { print("{\"unset\":", value::quoted(name)[..], ",\"path\":", value::quoted(file)[..], "}"); }
    return 0;
}

fn invalid(message: const u8[:], syntax: const u8[:]) -> i32 {
    write_stderr(str("error: ", message, "\n\nUsage: ", syntax, "\n\nFor more information, try '--help'.\n"));
    return 2;
}

fn problem(message: const u8[:]) -> i32 {
    write_stderr(str("Error: ", message, "\n"));
    return 1;
}

fn reject(message: const u8[:]) -> bool {
    write_stderr(str("Error: invalid env acl: ", message, "\n"));
    return false;
}

fn help(action: const u8[:], missing: bool = false) -> i32 {
    var text: u8[>..] = [];
    if action.len == 0 {
        text.append("Show or edit environment variables in \x60.aster/env.acl\x60\n\nUsage: aster env [OPTIONS] <COMMAND>\n\nCommands:\n");
        text.append("  show   Show merged tools and vars from env.acl layers\n  set    Set a project env var in \x60.aster/env.acl\x60\n");
        text.append("  unset  Remove a project env var from env.acl\n  help   Print this message or the help of the given subcommand(s)\n");
    } else if action == "show" {
        text.append("Show merged tools and vars from env.acl layers\n\nUsage: aster env show [OPTIONS]\n");
    } else if action == "set" {
        text.append("Set a project env var in \x60.aster/env.acl\x60\n\nUsage: aster env set [OPTIONS] <ASSIGNMENT>\n\nArguments:\n  <ASSIGNMENT>  \x60NAME=value\x60\n");
    } else if action == "unset" {
        text.append("Remove a project env var from env.acl\n\nUsage: aster env unset [OPTIONS] <NAME>\n\nArguments:\n  <NAME>  \n");
    } else { return invalid(str("unrecognized subcommand '", action, "'"), "aster env [OPTIONS] <COMMAND>"); }
    text.append("\nOptions:\n");
    if action == "set" || action == "unset" { text.append("      --global\n"); }
    if action.len > 0 { text.append("      --json\n"); }
    text.append("  -h, --help  Print help\n");
    if missing { write_stderr(text); return 2; }
    write_stdout(text);
    return 0;
}

fn ancestors(doc: Declarations&, project: const u8[:]) -> bool {
    var lengths: i64[>..] = [];
    var dir = project;
    loop {
        lengths.push(dir.len);
        let parent = path::dir(dir);
        if parent.len >= dir.len || parent == "." || (dir.len == 3 && dir[1] == ':') { break; }
        dir = parent;
    }
    while lengths.len > 0 {
        let end = lengths.pop();
        if !read(doc, config::join_path(project[..end], ".aster/env.acl")) { return false; }
    }
    return true;
}

fn read(doc: Declarations&, file: const u8[:]) -> bool {
    if stat_kind(file, false) == 0 { return true; }
    var resolved: u8[>..] = [];
    var raw: u8[>..] = [];
    if !realpath(file, resolved) { problem(str("cannot resolve env acl: ", file)); return false; }
    if stat_size(resolved, false) > MAX_FILE { return reject(LIMIT_ERROR); }
    if !store::read_bounded(resolved, MAX_FILE, raw) || !unicode::valid_utf8(raw) {
        problem(str("cannot read env acl: ", file));
        return false;
    }
    doc.layer++;
    var input = acl::Scanner { source: raw[..], .. };
    let root = acl::next(input);
    if root.tag == 0 { return true; }
    if root.raw != "env" { return reject("document must contain a single env block"); }
    if acl::next(input).tag != '{' { return reject("env block must not have labels"); }
    var tools = false;
    var vars = false;
    loop {
        let section = acl::next(input);
        if section.tag == '}' { break; }
        if section.tag != 'w' { return reject("env block must not have attributes"); }
        let opening = acl::next(input);
        if opening.tag == '=' { return reject("env block must not have attributes"); }
        let tool = section.raw == "tools";
        if !tool && section.raw != "vars" { return reject(str("unknown env child block: ", section.raw)); }
        if (tool && tools) || (!tool && vars) { return reject(str("duplicate ", section.raw, " block")); }
        if tool { tools = true; } else { vars = true; }
        let child = if tool { "tool" } else { "var" };
        if opening.tag != '{' { return reject(str(section.raw, " block must only contain ", child, " children")); }
        loop {
            let item = acl::next(input);
            if item.tag == '}' { break; }
            if item.tag != 'w' || item.raw != child { return reject(str("unknown ", section.raw, " child block: ", item.raw)); }
            if !declaration(doc, input, tool, child) { return false; }
        }
    }
    if acl::next(input).tag != 0 { return reject("document must contain a single env block"); }
    return true;
}

fn name_ok(name: const u8[:], tool: bool) -> bool {
    if name.len == 0 { return false; }
    for c, i in name {
        if c == '_' && (!tool || i > 0) { continue; }
        if c == '-' && tool && i > 0 { continue; }
        if !ascii::is_alnum(c) || (i == 0 && c >= '0' && c <= '9') { return false; }
    }
    return true;
}

// ACL preserves unknown escapes and treats single-quoted strings literally.
fn string(token: acl::Token, out: u8[>..]&) -> bool {
    let raw = token.raw;
    if token.tag == 'w' && raw.len > 0 && raw != "true" && raw != "false" && raw != "null" &&
       !(raw[0] >= '0' && raw[0] <= '9') && raw[0] != '-' {
        out.append(raw);
        return true;
    }
    if token.tag != 's' || raw.len < 2 || contains(raw, '\n') { return false; }
    var i = 1;
    while i + 1 < raw.len {
        let c = raw[i];
        i++;
        if c != '\\' { out.push(c); continue; }
        if i + 1 >= raw.len { return false; }
        let next = raw[i];
        i++;
        if next == raw[0] || (raw[0] == '"' && next == '\\') { out.push(next); }
        else if raw[0] == '"' && next == 'n' { out.push('\n'); }
        else if raw[0] == '"' && next == 'r' { out.push('\r'); }
        else if raw[0] == '"' && next == 't' { out.push('\t'); }
        else { out.push('\\'); out.push(next); }
    }
    return true;
}

fn declaration(doc: Declarations&, input: acl::Scanner&, tool: bool, child: const u8[:]) -> bool {
    let label = acl::next(input);
    var name: u8[>..] = [];
    if label.tag != 's' || !string(label, name) || acl::next(input).tag != '{' {
        return reject(str(child, " block requires exactly one label"));
    }
    if !name_ok(name, tool) {
        if tool { problem(str("invalid tool name: ", name[..])); return false; }
        if name.len == 0 { return reject("empty environment variable name"); }
        return reject(str("invalid environment variable name: ", name[..]));
    }
    let first = doc.values.len;
    let key = acl::next(input);
    if key.tag == '}' {
        if !tool { return reject(str("var ", name[..], " is missing value")); }
        add_value(doc, "latest");
    } else {
        if acl::next(input).tag != '=' { return reject(str(child, " block must not nest further blocks")); }
        if key.raw != (if tool { "version" } else { "value" }) {
            return reject(str("unknown ", child, " attribute: ", key.raw));
        }
        var token = acl::next(input);
        let array = tool && token.tag == '[';
        if array { token = acl::next(input); }
        while !array || token.tag != ']' {
            var text: u8[>..] = [];
            let accepted = string(token, text);
            let after = acl::next(input);
            if !accepted || after.tag == '(' {
                if !tool { return reject(str("var ", name[..], " value must be a string")); }
                return reject(str("tool ", name[..], if array { " versions must be strings" } else { " version must be a string or array" }));
            }
            if tool && !version(text, 0) { problem(str("invalid tool version: ", text[..])); return false; }
            add_value(doc, text);
            if doc.values.len - first > 10000 { return reject(VERSION_COUNT); }
            if !array { token = after; break; }
            if after.tag == ']' { break; }
            if after.tag != ',' { return reject("expected a comma in version list"); }
            token = acl::next(input);
        }
        if array { token = acl::next(input); }
        if token.tag != '}' { return reject(str("unknown ", child, " attribute: ", token.raw)); }
        if doc.values.len == first { return reject(VERSION_COUNT); }
    }
    add_entry(doc, tool, name, first);
    return true;
}

recursive fn version(raw: const u8[:], depth: i64) -> bool {
    if depth > 32 { return false; }
    let text = trim(raw);
    if text.len == 0 || contains(text, 0) { return false; }
    var literal = ascii::is_alnum(text[0]) || text[0] == '@';
    for c in text { if !ascii::is_alnum(c) && !contains("@_.-+", c) { literal = false; break; } }
    if literal && raw.len == text.len && find(text, "..") < 0 { return true; }
    if text.len > 1024 { return false; }
    let op, rest, operator = split_once(text, ':');
    var label = text;
    if operator {
        if op == "path" { return true; }
        if starts_with(op, "sub-") {
            each_split(op[4..], '.') { part =>
                let n, valid = parse_uint(part);
                if !valid || n > 4294967295 { return false; }
            }
            return version(rest, depth + 1);
        }
        if op != "prefix" && op != "ref" && op != "tag" && op != "branch" && op != "rev" { return false; }
        label = rest;
        if label.len == 0 { return op != "prefix"; }
    }
    if label[0] == '-' || label[0] == '/' { return false; }
    var dot = false;
    var i = 0;
    while i < label.len {
        let c = label[i];
        if c <= 32 || c == 127 || contains(":\\'\"\x60$;&|<>()", c) { return false; }
        let encoded = i+2 < label.len && c == '%' && label[i+1] == '2' && (label[i+2] == 'E' || label[i+2] == 'e');
        if dot && (encoded || c == '.') { return false; }
        dot = encoded || c == '.';
        i += if encoded { 3 } else { 1 };
    }
    return true;
}

fn add_value(doc: Declarations&, data: const u8[:]) {
    let start = doc.data.len;
    doc.data.append(data);
    doc.values.push(Span { start: start, end: doc.data.len });
}

fn add_entry(doc: Declarations&, tool: bool, name: const u8[:], first: i64) {
    let start = doc.data.len;
    doc.data.append(name);
    doc.entries.push(Entry { tool: tool, layer: doc.layer, name: Span { start: start, end: doc.data.len },
        first: first, count: doc.values.len - first, .. });
}

fn merge(doc: Declarations&) -> bool {
    let pool = doc.data[..];
    sort(doc.entries[..]) { a, b =>
        let order = compare(pool[a.name.start..a.name.end], pool[b.name.start..b.name.end]);
        (a.tool && !b.tool) || (a.tool == b.tool && (order < 0 || (order == 0 && a.layer > b.layer)))
    }
    for i in doc.entries.len {
        if i == 0 { continue; }
        let item = doc.entries[i];
        let last = doc.entries[i-1];
        let name = pool[item.name.start..item.name.end];
        if item.tool == last.tool && name == pool[last.name.start..last.name.end] {
            if item.layer == last.layer { return reject(str(if item.tool { "duplicate tool: " } else { "duplicate var: " }, name)); }
            doc.entries[i].removed = true;
        }
    }
    return true;
}

fn render(doc: const Declarations&, tools: bool, style: Format, out: u8[>..]&) {
    let section = if tools { "tools" } else { "vars" };
    let item = if tools { "tool" } else { "var" };
    let key = if tools { "version" } else { "value" };
    if style == .Json { out.push('{'); }
    if style == .Text { format(out, "# ", section, "\n"); }
    var seen = false;
    for row in doc.entries {
        if row.tool != tools || row.removed { continue; }
        let name = doc.data[row.name.start..row.name.end];
        if style == .Json {
            if seen { out.push(','); }
            format(out, "\n    \"", name, "\": ");
            if row.count > 1 { out.push('['); }
        } else if style == .Acl {
            if !seen { format(out, "  ", section, " {\n"); }
            format(out, "    ", item, " \"", name, "\" {\n      ", key, " = ");
            if row.count > 1 { out.push('['); }
        }
        for index in row.count {
            let ref = doc.values[row.first + index];
            let data = doc.data[ref.start..ref.end];
            if style == .Text {
                format(out, name, if tools { " = " } else { "=" }, data, "\n");
            } else {
                if index > 0 { out.append(if style == .Acl { ", " } else { "," }); }
                if style == .Json {
                    if row.count > 1 { out.append("\n      "); }
                    json::format_string(out, data);
                } else {
                    out.push('"');
                    for c in data {
                        if c == '\n' { out.append("\\n"); }
                        else if c == '\r' { out.append("\\r"); }
                        else if c == '\t' { out.append("\\t"); }
                        else {
                            if c == '"' || c == '\\' { out.push('\\'); }
                            out.push(c);
                        }
                    }
                    out.push('"');
                }
            }
        }
        if row.count > 1 && style != .Text { out.append(if style == .Acl { "]" } else { "\n    ]" }); }
        if style == .Acl { out.append("\n    }\n"); }
        seen = true;
    }
    if style == .Acl && seen { out.append("  }\n"); }
    if style == .Text && !seen { out.append("(none)\n"); }
    if style == .Json { out.append(if seen { "\n  }" } else { "}" }); }
}

fn edit(doc: Declarations&, file: const u8[:], set: bool, name: const u8[:], data: const u8[:]) -> bool {
    let exists = stat_kind(file, false) != 0;
    if !exists && !set { problem(str("env acl not found: ", file)); return false; }
    var target: u8[>..] = [];
    if exists {
        if !realpath(file, target) { problem(str("cannot resolve env acl: ", file)); return false; }
    } else { target.append(file); }
    if !read(doc, target) { return false; }
    if set {
        if !name_ok(name, false) { return reject(str("invalid environment variable name: ", name)); }
        doc.layer++;
        let first = doc.values.len;
        add_value(doc, data);
        add_entry(doc, false, name, first);
    }
    if !merge(doc) { return false; }
    if !set {
        var matched = false;
        for row, i in doc.entries {
            if !row.tool && doc.data[row.name.start..row.name.end] == name {
                doc.entries[i].removed = true;
                matched = true;
            }
        }
        if !matched { problem(str("variable not set: ", name)); return false; }
    }
    var output = str("env {\n");
    let start = output.len;
    render(doc, true, .Acl, output);
    render(doc, false, .Acl, output);
    if output.len == start { output = str("env { }"); } else { output.push('}'); }
    if output.len > MAX_FILE { return reject(LIMIT_ERROR); }
    let mode = stat_mode(target, false);
    if !os::make_dir_all(path::dir(target)) || (exists && mode < 0) || !write_file_atomic(target, output) ||
       (exists && !chmod(target, mode & 511)) {
        problem(str("failed to write env acl: ", file));
        return false;
    }
    return true;
}
