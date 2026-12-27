// Read the persisted pager projection across workspace buckets. The ACP
// catalog has a different scope and cannot disambiguate duplicate IDs.
namespace usagecommand;
import std;
import .auth_cache;
import os;
import .options;
import path;
import json;
import text.unicode;
import aster_json;
import aster_os;
import aster_core.store_files;
import aster_core.config_paths;

fn valid_id(id: const u8[:]) -> bool {
    return id.len > 0 && id != "." && id != ".." && !contains(id, '/') && !contains(id, '\\') && unicode::valid_utf8(id);
}

fn locate(id: const u8[:], require_summary: bool = true) -> u8[>..] {
    if !valid_id(id) || id[0] == '.' { return []; }
    let home = store::product_home();
    let root = config::join_path(home, "sessions");
    if stat_kind(home, false) != 2 || stat_kind(root, false) != 2 { return []; }
    var buckets: dirscan::Entry[>..] = [];
    if !dirscan::read(root, buckets) || buckets.len > 16384 { return []; }
    var found: u8[>..] = [];
    for bucket in buckets {
        if bucket.kind != 2 { continue; }
        let parent = config::join_path(root, bucket.name);
        var entries: dirscan::Entry[>..] = [];
        if !dirscan::read(parent, entries) || entries.len > 16384 { return []; }
        for entry in entries {
            if entry.kind != 2 || entry.name[..] != id { continue; }
            let directory = config::join_path(parent, entry.name);
            if require_summary && stat_kind(config::join_path(directory, "summary.json"), false) != 1 { continue; }
            if found.len != 0 { return []; }
            found.append(directory[..]);
        }
    }
    return found;
}

const USAGE = "aster usage [OPTIONS] <SESSION_ID> [TURN]";
const REQUIRED = "aster usage <SESSION_ID> [TURN]";

fn invalid(reason: const u8[:], synopsis: const u8[:] = "") -> i32 {
    write_stderr(str("error: ", reason, "\n\n"));
    if synopsis.len != 0 { write_stderr(str("Usage: ", synopsis, "\n\n")); }
    write_stderr("For more information, try '--help'.\n");
    return 2;
}

fn run(start: i32) -> i32 {
    var index = start as i64;
    var global = cli::Global { .. };
    var literal = false;
    var entered = false;
    var id: u8[>..] = [];
    var turn = -1;
    while index < arg_count() {
        var token: u8[>..] = [];
        arg(index, token);
        index++;
        if !literal && token[..] == "--" { literal = true; continue; }
        if !literal && (token[..] == "-h" || token[..] == "--help") {
            return cli::command_help(.Usage);
        }
        if !literal {
            let status = cli::global_option(global, token, index, USAGE, true);
            if status == 0 { continue; }
            if status > 0 { return status; }
        }
        if !literal && token.len > 1 && token[0] == '-' {
            return invalid(str("unexpected argument '", token[..], "' found\n\n  tip: to pass '", token[..],
                "' as a value, use '-- ", token[..], "'"), if starts_with(token, "--") { REQUIRED } else { USAGE });
        }
        if !entered { id.append(token[..]); entered = true; continue; }
        if turn >= 0 { return invalid(str("unexpected argument '", token[..], "' found"), USAGE); }
        let number, ok = parse_uint(token);
        if !ok || number > 4294967295 {
            let reason = str("invalid value '", token[..], "' for '[TURN]': ");
            if ok { return invalid(str(reason[..], number, " is not in 0..=4294967295")); }
            if token.len == 0 { return invalid(str(reason[..], "cannot parse integer from empty string")); }
            for c in token { if !ascii::is_digit(c) { return invalid(str(reason[..], "invalid digit found in string")); } }
            return invalid(str(reason[..], "number too large to fit in target type"));
        }
        turn = number as! i64;
    }
    if !entered {
        return invalid("the following required arguments were not provided:\n  <SESSION_ID>",
            str("aster usage", global.labels[..], " <SESSION_ID> [TURN]"));
    }
    open_debug_log(start, global.file);
    let failed = str("Error: Failed to read usage for session '", id[..], "'");
    if !valid_id(id) {
        write_stderr(str(failed[..], ": invalid relocation session id: ", value::quoted(id)[..], "\n"));
        return 1;
    }
    account::startup();
    let directory = locate(id);
    if directory.len == 0 { write_stderr(str("Error: Session '", id[..], "' not found.\n")); return 1; }
    let file = config::join_path(directory, "usage.json");
    var raw: u8[>..] = [];
    if stat_kind(file, false) == 1 && !store::read_bounded(file, store::MAX_HISTORY, raw) {
        write_stderr(str(failed[..], "\n"));
        return 1;
    }
    if trim(raw[..]).len == 0 {
        write_stderr(str("Error: No usage recorded for session '", id[..], "'.\n"));
        return 1;
    }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, problem = json::parse(raw, nodes, strings);
    var out = str("{");
    var issue = Issue { .. };
    if problem.len != 0 || !unicode::valid_utf8(raw) || !payload(out, doc, turn, issue) {
        let reason = if problem.len != 0 { syntax_error(raw) } else { describe(raw, nodes, issue) };
        write_stderr(str(failed[..], ": ", reason[..], "\n"));
        return 1;
    }
    if turn >= 0 && out.len == 0 {
        write_stderr(str("Error: Turn ", turn, " not found in session '", id[..], "'.\n"));
        return 1;
    }
    print(out[..]);
    return 0;
}

// The pager opens its debug sink after successful argument parsing. The
// local usage reader emits no events. Never truncate an existing log.
fn open_debug_log(start: i32, supplied: bool) {
    var requested = supplied;
    var i = 1;
    while !requested && i < start - 1 {
        var flag: u8[>..] = [];
        arg(i, flag);
        i++;
        if flag[..] == "--leader-socket" { i++; }
        requested = flag[..] == "--debug-file" || starts_with(flag, "--debug-file=");
    }
    var file: u8[>..] = [];
    if !requested || !env("GROK_DEBUG_LOG", file) || file.len == 0 || stat_kind(file, false) != 0 { return; }
    let parent = path::dir(file);
    if is_dir(parent) || os::make_dir_all(parent) { append_file(file, ""); }
}

fn indent(out: u8[>..]&, level: i64) {
    out.push('\n');
    for i in level { out.append("  "); }
}

fn key(out: u8[>..]&, level: i64, name: const u8[:]) {
    if out[out.len - 1] != '{' { out.push(','); }
    indent(out, level);
    json::format_key(out, name);
    out.push(' ');
}

fn optional_text(out: u8[>..]&, issue: Issue&, row: json::Node?, name: const u8[:], level: i64, required: bool) -> bool {
    let field = json::member(row, name);
    let text, ok = json::as_string(field);
    if field && !ok { return mismatch(issue, field, "a string"); }
    if required || text.len > 0 {
        key(out, level, name);
        json::format_string(out, text);
    }
    return true;
}

fn payload(out: u8[>..]&, doc: json::Node?, turn: i64, issue: Issue&) -> bool {
    if !value::is_object(doc) { return mismatch(issue, doc, "struct SessionUsageFile"); }
    if !optional_text(out, issue, doc, "sessionId", 1, turn >= 0) ||
        !optional_text(out, issue, doc, "updatedAt", 1, turn >= 0) { return false; }
    key(out, 1, "session");
    out.push('{');
    if !summary(out, issue, json::member(doc, "session"), 2) { return false; }
    key(out, 1, "turns");
    out.push('[');
    let rows = json::member(doc, "turns");
    var found = false;
    if rows {
        if !value::is_array(rows) { return mismatch(issue, rows, "a sequence"); }
        json::each(rows) { row =>
            if !value::is_object(row) { return mismatch(issue, row, "struct TurnUsage"); }
            let number = json::member(row, "turnNumber");
            if !number { return mismatch(issue, row, "turnNumber"); }
            let n, valid = json::as_i64(number);
            if !valid || n < 0 || n > 4294967295 { return mismatch(issue, number, "u32"); }
            var entry = str("{");
            key(entry, 3, "turnNumber");
            json::format_int(entry, n);
            if !optional_text(entry, issue, row, "endedAt", 3, false) || !summary(entry, issue, row, 3) { return false; }
            // Validate even unselected turns. Serde loads the entire file first.
            if turn < 0 || (n == turn && !found) {
                if found { out.push(','); }
                if entry.len > store::MAX_HISTORY - out.len { return false; }
                indent(out, 2);
                out.append(entry[..]);
                found = true;
            }
        }
    }
    if found { indent(out, 1); }
    out.append("]\n}");
    if turn >= 0 && !found { out.clear(); }
    return true;
}

recursive fn summary(out: u8[>..]&, issue: Issue&, row: json::Node?, level: i64) -> bool {
    if level > 128 || out.len > store::MAX_HISTORY { return false; }
    if row && !value::is_object(row) { return mismatch(issue, row, "struct UsageSummary"); }
    for name in ["inputTokens", "outputTokens", "cachedReadTokens", "cacheCreationTokens", "reasoningTokens",
                 "totalTokens", "modelCalls", "costUsdTicks", "costIsPartial", "usageIsIncomplete", "turnCount", "primaryModelId"] {
        let field = json::member(row, name);
        if name == "costIsPartial" || name == "usageIsIncomplete" {
            let enabled, ok = json::as_bool(field);
            if field && !ok { return mismatch(issue, field, "a boolean"); }
            if !enabled { continue; }
            key(out, level, name);
            out.append("true");
        } else if name == "primaryModelId" || name == "costUsdTicks" {
            if field {
                match field.val {
                    Null => {},
                    _ => {
                        let _, integer = json::as_i64(field);
                        let _, text = json::as_string(field);
                        if name == "costUsdTicks" && !integer { return mismatch(issue, field, "i64"); }
                        if name == "primaryModelId" && !text { return mismatch(issue, field, "a string"); }
                        key(out, level, name);
                        value::write(out, field);
                    },
                }
            }
        } else {
            let n, valid = json::as_i64(field);
            if field && (!valid || n < 0) { return mismatch(issue, field, "u64"); }
            if name == "turnCount" && n == 0 { continue; }
            key(out, level, name);
            json::format_int(out, n);
        }
    }
    let models = json::member(row, "modelUsage");
    if models {
        if !value::is_object(models) { return mismatch(issue, models, "a map"); }
        if models.first {
            key(out, level, "modelUsage");
            out.push('{');
            json::each(models) { model =>
                key(out, level + 1, model.key);
                out.push('{');
                if !summary(out, issue, model, level + 2) { return false; }
            }
            indent(out, level);
            out.push('}');
        }
    }
    indent(out, level - 1);
    out.push('}');
    return true;
}

// The document tree has no source spans. Recover the failing value's span
// from the document's preorder only when decoding fails.
struct Issue { field: json::Node? = null, expected: const u8[:] = "" }

fn mismatch(issue: Issue&, field: json::Node?, expected: const u8[:]) -> bool {
    issue.field .= field;
    issue.expected = expected;
    return false;
}

fn location(raw: const u8[:], pos: i64, message: const u8[:]) -> u8[>..] {
    var line = 1;
    var start = 0;
    for c, i in raw[..min(pos, raw.len)] {
        if c == '\n' { line++; start = i + 1; }
    }
    return str(message, " at line ", line, " column ", pos - start);
}

fn syntax_error(raw: const u8[:]) -> u8[>..] {
    var reader = json::reader(raw);
    json::skip(reader);
    json::finish(reader);
    let at = reader.error_at;
    let reason = reader.error;
    if at >= raw.len {
        let context = if reason == "expected a key" || reason == "expected ',' or '}'" { "an object" }
            else if reason == "expected ',' or ']'" || ends_with(trim_end(raw), "[") { "a list" }
            else { "a value" };
        return location(raw, at, str("EOF while parsing ", context));
    }
    let detail = if (raw[at] == '}' || raw[at] == ']') && ends_with(trim_end(raw[..at]), ",") { "trailing comma" }
        else if reason == "expected a key" { "key must be a string" }
        else if reason == "expected a value" { "expected value" }
        else if reason == "bad number" { "invalid number" }
        else if reason == "trailing input" { "trailing characters" }
        else { reason };
    return location(raw, at + 1, detail);
}

fn describe(raw: const u8[:], nodes: json::Node[:], issue: const Issue&) -> u8[>..] {
    var reader = json::reader(raw);
    for &node in nodes {
        var c = json::peek(reader);
        while c == '}' || c == ']' || c == ',' {
            reader.pos++;
            c = json::peek(reader);
        }
        if c == '"' {
            let start = reader.pos;
            json::skip(reader);
            if json::peek(reader) == ':' { reader.pos++; c = json::peek(reader); }
            else { reader.pos = start; }
        }
        let container = c == '{' || c == '[';
        if node .== issue.field {
            if issue.expected == "turnNumber" {
                json::skip(reader);
                return location(raw, reader.pos, "missing field `turnNumber`");
            }
            let pos = reader.pos;
            if container { reader.pos++; } else { json::skip(reader); }
            let part = raw[pos..reader.pos];
            var reason = str("invalid type: ");
            match node.val {
                Null => { reason.append("null"); },
                Bool => { format(reason, "boolean `", part, "`"); },
                Int => {
                    if issue.expected == "u64" || issue.expected == "u32" { reason = str("invalid value: "); }
                    format(reason, "integer `", part, "`");
                },
                Num => { format(reason, "floating point `", part, "`"); },
                Str x => { format(reason, "string ", value::quoted(x.s)[..]); },
                Arr => { reason.append("sequence"); },
                Obj => { reason.append("map"); },
            }
            format(reason, ", expected ", issue.expected);
            return location(raw, reader.pos, reason);
        }
        if container { reader.pos++; } else { json::skip(reader); }
    }
    return str("invalid usage data");
}
