// A pager summary owns its ID, including hidden rows.
// Consult the ACP catalog only for sessions with no pager record.
namespace sessions;
import std;
import .auth_cache;
import .command_args;
import .usage_command;
import aster_acp_client;
import os;
import path;
import .options;
import .session_remote;
import json;
import uuid;
import aster_sqlite;
import time;
import text.unicode;
import aster_os;
import aster_json;
import aster_core.store_files;
import aster_core.config_paths;
import aster_core.session_catalog;
import .persistence;

struct Row {
    id: u8[..128] = "",
    created: u8[..10] = "",
    updated: u8[..10] = "",
    timestamp: i64 = 0,
    active: i64 = 0,
    nanos: i64 = 0,
    labeled: bool = false,
    manual: bool = false,
    headless: bool = false,
    label: u8[..256] = "",
    title: i64 = 0,
    end: i64 = 0,
    prompt_end: i64 = 0,
    position: i64 = 0,
}

root struct History {
    rows: Row[>..] = [],
    titles: u8[>..] = [],
    workspace: u8[>..] = [],
    directory: u8[>..] = [],
    budget: i64 = 67108864,
}

const LIST = "aster sessions list [OPTIONS]";
const SEARCH = "aster sessions search [OPTIONS] <QUERY>";
const COMMAND = "aster sessions [OPTIONS] <COMMAND>";

fn run(start: i32, identity: const u8[:]) -> i32 {
    var index = start as i64;
    var action: u8[>..] = [];
    var global = cli::Global { .. };
    while index < arg_count() {
        arg(index, action);
        index++;
        let status = cli::global_option(global, action, index, COMMAND);
        if status < 0 { break; }
        if status > 0 { return status; }
        action.clear();
    }
    if action[..] == "help" && index < arg_count() {
        action.clear();
        arg(index, action);
        return help(action);
    }
    if action[..] == "help" || action[..] == "-h" || action[..] == "--help" { return help(""); }
    if action[..] == "delete" {
        var args = cmdargs::Args { .. };
        let parsed = cmdargs::parse(args, "sessions", start);
        if parsed >= 0 { return parsed; }
        return retire(identity, cmdargs::get(args, "id"));
    }
    let searching = action[..] == "search";
    if !searching && action[..] != "list" {
        if starts_with(action, "-") { return unexpected(action, COMMAND); }
        if action.len == 0 { return clihelp::path("sessions", false, true); }
        return error(str("unrecognized subcommand '", action[..], "'"), COMMAND);
    }
    let usage = if searching { SEARCH } else { LIST };
    var requested = false;
    var limit = 20;
    var query: u8[>..] = [];
    var entered = false;
    var literal = false;
    while index < arg_count() {
        var token: u8[>..] = [];
        arg(index, token);
        index++;
        if !literal && (token[..] == "-h" || token[..] == "--help") { return help(action); }
        if !literal && token[..] == "--" { literal = true; continue; }
        if !literal {
            let status = cli::global_option(global, token, index, usage);
            if status == 0 { continue; }
            if status > 0 { return status; }
        }
        if !literal && (token[..] == "--limit" || starts_with(token, "--limit=") || starts_with(token, "-n")) {
            if requested { return error("the argument '--limit <LIMIT>' cannot be used multiple times", usage); }
            requested = true;
            var value: u8[>..] = [];
            if token[..] == "-n" || token[..] == "--limit" {
                if index == arg_count() { return error("a value is required for '--limit <LIMIT>' but none was supplied", ""); }
                arg(index, value);
                index++;
                if starts_with(value, "-") { return unexpected(value, usage); }
            } else {
                let offset = if starts_with(token, "--") { 8 } else if token[2] == '=' { 3 } else { 2 };
                value.append(token[offset..]);
            }
            let number, valid = parse_uint(value);
            if !valid {
                var overflow = value.len > 0;
                for c in value { if c < '0' || c > '9' { overflow = false; } }
                let reason = if overflow { "number too large to fit in target type" } else if value.len == 0 {
                    "cannot parse integer from empty string" } else { "invalid digit found in string" };
                return error(str("invalid value '", value[..], "' for '--limit <LIMIT>': ", reason), "");
            }
            limit = min(number, 9223372036854775807) as! i64;
            continue;
        }
        if !searching || entered || (!literal && starts_with(token, "-") && token.len > 1) {
            return unexpected(token, usage);
        }
        query.append(token[..]);
        entered = true;
    }
    if searching && !entered {
        return error("the following required arguments were not provided:\n  <QUERY>", "aster sessions search <QUERY>");
    }
    account::startup();
    var history = History { .. };
    if !load(history, "", searching) {
        write_stderr("Error: Failed to read the local session inventory within its limits.\n");
        return 1;
    }
    if searching { return search(history, query, limit); }
    listing(history, limit);
    return 0;
}

// The companion verifies both the effect log and the pager record under
// their write fences. Never remove a directory based on a CLI argument.
fn retire(identity: const u8[:], id: const u8[:]) -> i32 {
    let _, valid = uuid::parse(id);
    if !valid {
        write_stderr(str("Error: invalid session identifier: ", value::quoted(id)[..], "\n"));
        return 2;
    }
    account::startup();
    let dir = usagecommand::locate(id);
    if dir.len == 0 {
        write_stderr(str("Error: Session '", id, "' not found.\n"));
        return 1;
    }
    var workspace: u8[>..] = [];
    var raw: u8[>..] = [];
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    if !store::read_bounded(config::join_path(dir, "summary.json"), 4194304, raw) {
        write_stderr("Error: Cannot read local session summary\n");
        return 1;
    }
    let summary, err = json::parse(raw, nodes, strings);
    let info = json::member(summary, "info");
    let recorded_cwd = value::text(info, "cwd");
    var expected: u8[>..] = [];
    if err.len != 0 || value::text(info, "id") != id || !path::is_abs(recorded_cwd) || contains(recorded_cwd, 0) ||
       !realpath(recorded_cwd, workspace) || !is_dir(workspace) ||
       !projection::session_directory(workspace, id, expected, false) || expected[..] != dir[..] {
        write_stderr(str("Error: Session '", id, "' has an invalid local record.\n"));
        return 1;
    }
    var client = acpclient::Client { .. };
    defer acpclient::close(client);
    var work: u8[>..] = [];
    if !acpclient::connect(client, identity, workspace, work, "", "", false) {
        acpclient::startup_error(client, "Error: ");
        return 1;
    }
    if !client.paired || !client.aster {
        write_stderr("Error: A paired Aster companion is required to delete a session\n");
        return 1;
    }
    let params = str("{\"sessionId\":", value::quoted(id)[..], ",\"cwd\":", value::quoted(workspace)[..], "}");
    if !acpclient::handshake(client, .Retire, "_aster/session/delete", params) {
        acpclient::startup_error(client, "Error: ");
        return 1;
    }
    write_stdout(str("Deleted session ", id, "\n"));
    return 0;
}

fn help(action: const u8[:]) -> i32 {
    if action == "delete" { return clihelp::path("sessions delete"); }
    if action == "search" { return cli::command_help(.Search); }
    if action == "list" { return cli::command_help(.List); }
    if action.len == 0 { return cli::command_help(.Sessions); }
    return unexpected(action, COMMAND);
}

fn unexpected(token: const u8[:], usage: const u8[:]) -> i32 {
    return error(str("unexpected argument '", token, "' found"), usage);
}

fn error(reason: const u8[:], usage: const u8[:]) -> i32 {
    write_stderr(str("error: ", reason, "\n\n"));
    if usage.len > 0 { write_stderr(str("Usage: ", usage, "\n\n")); }
    write_stderr("For more information, try '--help'.\n");
    return 2;
}

fn load(history: History&, directory: const u8[:] = "", include_empty: bool = false) -> bool {
    var work = str(directory);
    if (work.len == 0 && !cwd(work)) || !realpath(work, history.workspace) || !unicode::valid_utf8(history.workspace) { return false; }
    let name, hashed = projection::folder(history.workspace);
    let home = store::product_home();
    let sessions = config::join_path(home, "sessions");
    history.directory.append(config::join_path(sessions, name));
    for dir in [home[..], sessions[..], history.directory[..]] {
        let kind = stat_kind(dir, false);
        if kind != 0 && kind != 2 { return false; }
    }
    if stat_kind(history.directory, false) == 2 {
        if hashed {
            var recorded: u8[>..] = [];
            if !store::read_bounded(config::join_path(history.directory, ".cwd"), 4096, recorded) ||
               recorded[..] != history.workspace[..] { return false; }
        }
        var entries: dirscan::Entry[>..] = [];
        if !dirscan::read(history.directory, entries) || entries.len > 16384 { return false; }
        for entry in entries {
            if entry.kind != 2 || !inventory::valid_name(entry.name) { continue; }
            let dir = config::join_path(history.directory, entry.name);
            let file = config::join_path(dir, "summary.json");
            if stat_kind(file, false) != 1 { continue; }
            var raw: u8[>..] = [];
            if !store::read_bounded(file, min(history.budget, 4194304), raw) { return false; }
            history.budget -= raw.len;
            summary(history, entry.name, raw, include_empty);
        }
    }
    let root = config::join_path(history.workspace, ".aster");
    var raw: u8[>..] = [];
    let request = inventory::Query { limit: 4096, .. };
    if !inventory::list(root, history.workspace, request, raw) { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let result, err = json::parse(raw, nodes, strings);
    if err.len > 0 { return false; }
    let items = json::member(result, "sessions");
    guard items else { return false; }
    json::each(items) { item =>
        let id = value::text(item, "id");
        if inventory::valid_name(id) && value::number(item, "numMessages") > 0 {
            let dir = config::join_path(history.directory, id);
            if stat_kind(dir, false) == 0 || (stat_kind(dir, false) == 2 &&
               stat_kind(config::join_path(dir, "summary.json"), false) == 0) {
                let created = value::text(item, "createdAt");
                let updated = value::text(item, "updatedAt");
                var row = Row { .. };
                row.headless = value::text(item, "sessionKind") == "headless";
                if dates(row, if created.len == 0 { updated } else { created }, updated, "") {
                    add(history, row, id, value::text(item, "summary"), value::text(item, "firstPrompt"));
                }
            }
        }
    }
    let meta = json::member(json::member(result, "_meta"), "asterCode/sessionCatalog");
    if value::flag(meta, "incomplete") { write_stderr("warning: incomplete local session catalog\n"); }
    return true;
}

fn summary(history: History&, id: const u8[:], raw: const u8[:], include_empty: bool) {
    if !unicode::valid_utf8(raw) { return; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let record, err = json::parse(raw, nodes, strings);
    let info = json::member(record, "info");
    let count = value::number(record, "num_messages", -1);
    let text, valid_text = json::as_string(json::member(record, "session_summary"));
    let _, valid_model = json::as_string(json::member(record, "current_model_id"));
    if err.len != 0 || value::text(info, "id") != id || value::text(info, "cwd") != history.workspace[..] ||
       !valid_model || !valid_text || count < 0 { return; }
    let kind = value::text(record, "session_kind");
    let hidden, explicit = json::as_bool(json::member(record, "hidden"));
    if hidden || (!explicit && starts_with(kind, "subagent")) { return; }
    var row = Row { .. };
    if !dates(row, value::text(record, "created_at"), value::text(record, "updated_at"),
              value::text(record, "last_active_at")) { return; }
    let label, labeled = json::as_string(json::member(record, "worktree_label"));
    if label.len > row.label.cap { return; }
    row.labeled = labeled;
    row.label.append(label);
    let generated = trim(value::text(record, "generated_title"));
    row.manual = generated.len > 0 && value::flag(record, "title_is_manual");
    row.headless = kind == "headless";
    let title = if generated.len > 0 { generated } else { text };
    if !include_empty && count == 0 && trim(title).len == 0 && label.len == 0 && kind != "fork" && kind != "worktree" { return; }
    add(history, row, id, title);
}

fn dates(row: Row&, created: const u8[:], updated: const u8[:], active: const u8[:]) -> bool {
    var stamp = 0;
    var first: u8[>..] = [];
    var last: u8[>..] = [];
    let time_key = if active.len > 0 { active } else { updated };
    if !time::parse_rfc3339(created, stamp) || !time::format_rfc3339(stamp, first) ||
       !time::parse_rfc3339(updated, row.timestamp) || !time::format_rfc3339(row.timestamp, last) ||
       !time::parse_rfc3339(time_key, row.active) { return false; }
    row.created.append(first[..10]);
    row.updated.append(last[..10]);
    // The pager persists subsecond precision. Unrelated turns often share a second.
    if time_key[19] == '.' {
        var scale = 100000000;
        var i = 20;
        while scale > 0 && i < time_key.len && time_key[i] >= '0' && time_key[i] <= '9' {
            row.nanos += (time_key[i] - '0') * scale;
            scale /= 10;
            i++;
        }
    }
    return true;
}

fn add(history: History&, row: Row&, id: const u8[:], title: const u8[:], prompt: const u8[:] = "") {
    row.id.append(id);
    row.title = history.titles.len;
    history.titles.append(title);
    row.end = history.titles.len;
    history.titles.append(prompt);
    row.prompt_end = history.titles.len;
    history.rows.push(row);
}

fn listing(history: History&, limit: i64) {
    let count = min(limit, history.rows.len);
    if count == 0 { print("No sessions found."); return; }
    sort(history.rows[..]) { a, b =>
        a.active > b.active || (a.active == b.active && (a.nanos > b.nanos ||
            (a.nanos == b.nanos && compare(a.id, b.id) < 0)))
    }
    for i in count { history.rows[i].position = i; }
    sort(history.rows[..count]) { a, b =>
        (a.labeled && !b.labeled) || (a.labeled == b.labeled && (compare(a.label, b.label) < 0 ||
            (a.label[..] == b.label[..] && a.position < b.position)))
    }
    for row, i in history.rows[..count] {
        if i == 0 || row.labeled != history.rows[i - 1].labeled || row.label[..] != history.rows[i - 1].label[..] {
            if row.labeled { print("\nLabel: ", row.label[..]); } else { print("\n(no label)"); }
            print("SESSION ID                            CREATED     UPDATED     STATUS      SUMMARY");
        }
        let title = history.titles[row.title..row.end];
        var end = 0;
        for j in 50 {
            var cp: u32 = 0;
            var width = 0;
            if end == title.len || !unicode::decode_rune(title, end, cp, width) { break; }
            end += width;
        }
        print(row.id[..], "  ", row.created[..], "  ", row.updated[..], "  local  ",
            if end > 0 { title[..end] } else { "(no summary)" });
    }
}

// Rebuild only this workspace in memory. Never open or mutate the pager's
// persistent index, which another running client may own.
fn search(history: History&, query: const u8[:], limit: i64) -> i32 {
    var output: u8[>..] = [];
    let db = sqlite::connect(":memory:", true, true);
    defer { if db != 0 { sqlite::close_v2(db); } }
    if db == 0 || !sqlite::execute(db, "PRAGMA temp_store=MEMORY") ||
       !sqlite::execute(db, "CREATE VIRTUAL TABLE docs USING fts5(title,content,id UNINDEXED,updated UNINDEXED)") ||
       !index_rows(db, history) || !find_hits(db, query, limit, output) {
        write_stderr("Error: Cannot search the local session index. SQLite FTS5 and readable session records are required.\n");
        return 1;
    }
    write_stdout(output);
    return 0;
}

fn index_rows(db: u64, history: History&) -> bool {
    for row in history.rows {
        let stmt = sqlite::prepare(db, "INSERT INTO docs(title, content, id, updated) VALUES (?1, ?2, ?3, ?4)");
        if stmt == 0 { return false; }
        defer sqlite::finalize(stmt);
        var content: u8[>..] = [];
        if row.prompt_end > row.end {
            content.append(history.titles[row.end..row.prompt_end]);
        } else {
            let dir = config::join_path(history.directory, row.id);
            let path = config::join_path(dir, "updates.jsonl");
            if stat_kind(path, false) != 0 {
                var data: u8[>..] = [];
                if !store::read_bounded(path, min(history.budget, 16777216), data) || !unicode::valid_utf8(data) { return false; }
                history.budget -= data.len;
                if !transcript(row.id, data, content) { return false; }
            }
        }
        var cut = max(0, content.len - 200000);
        while cut < content.len && (content[cut] & 192) == 128 { cut++; }
        if !sqlite::bind(stmt, 1, history.titles[row.title..row.end]) || !sqlite::bind(stmt, 2, content[cut..]) ||
           !sqlite::bind(stmt, 3, row.id) || sqlite::bind_i64(stmt, 4, row.timestamp) != 0 ||
           sqlite::step(stmt) != sqlite::DONE { return false; }
    }
    return true;
}

fn transcript(id: const u8[:], data: const u8[:], out: u8[>..]&) -> bool {
    var assistant: u8[>..] = [];
    var tools: u8[>..] = [];
    var previous_user = false;
    var previous_assistant = false;
    var calls = 0;
    each_split(data, '\n') { line =>
        if trim(line).len > 0 {
            var nodes: json::Node[>..] = [];
            var strings: u8[>..] = [];
            let record, err = json::parse(line, nodes, strings);
            let params = json::member(record, "params");
            let update = json::member(params, "update");
            if err.len != 0 || value::text(params, "sessionId") != id { return false; }
            let kind = value::text(update, "sessionUpdate");
            let part = json::member(update, "content");
            let text = if value::text(part, "type") == "text" { value::text(part, "text") } else { "" };
            if kind == "user_message_chunk" {
                if !previous_user && out.len > 0 { out.append("\n\n"); }
                out.append(text);
            } else if kind == "agent_message_chunk" && text.len > 0 && assistant.len < 100000 {
                if assistant.len > 0 { assistant.push(if previous_assistant { ' ' } else { '\n' }); }
                assistant.append(unicode::truncate_utf8(text, 100000 - assistant.len));
            } else if kind == "tool_call" && calls < 200 {
                calls++;
                let title = value::text(update, "title");
                if title.len > 0 { format(tools, title, "\n"); }
                let locations = json::member(update, "locations");
                if locations {
                    json::each(locations) { item =>
                        let path = value::text(item, "path");
                        if path.len > 0 { format(tools, path, "\n"); }
                    }
                }
            }
            previous_user = kind == "user_message_chunk";
            if kind != "agent_thought_chunk" { previous_assistant = kind == "agent_message_chunk"; }
        }
    }
    format(out, "\n\n", trim(assistant[..]), "\n\n", trim(unicode::truncate_utf8(tools, 100000)));
    return true;
}

fn find_hits(db: u64, raw: const u8[:], limit: i64, out: u8[>..]&) -> bool {
    let query = trim(raw);
    if raw.len > 4096 || !unicode::valid_utf8(raw) { return false; }
    var hits: u8[..128][>..] = [];
    if limit > 0 && query.len > 0 {
        var hex = 0;
        for c in query {
            if c == '-' { continue; }
            if !contains("0123456789abcdefABCDEF", c) { hex = 0; break; }
            hex++;
        }
        let _, exact_id = uuid::parse(query);
        if hex >= 8 && !select_rows(db, query, limit, true, out, hits) { return false; }
        if hits.len == 0 && !exact_id {
            var all: u8[>..] = [];
            var any: u8[>..] = [];
            match_queries(query, all, any);
            if !select_rows(db, all, limit, false, out, hits) { return false; }
            if hits.len == 0 && any[..] != all[..] && !select_rows(db, any, limit, false, out, hits) { return false; }
        }
    }
    let remote = session_registry::search(db, raw, limit, hits, out);
    format(out, "\nTotal: ", hits.len + remote, "\n");
    return true;
}

// Match the pager's FTS query grammar. Local terms are literal quoted
// prefixes. Only all-letter ASCII words participate in plural stemming.
fn match_queries(query: const u8[:], all: u8[>..]&, any: u8[>..]&) {
    var start = 0;
    var letters = true;
    var found = false;
    for i in query.len + 1 {
        if i < query.len && (ascii::is_alnum(query[i]) || query[i] == '_' || query[i] == '-') {
            if ascii::is_alnum(query[i]) { found = true; }
            if !ascii::is_alnum(query[i]) || (query[i] >= '0' && query[i] <= '9') { letters = false; }
            continue;
        }
        if found {
            var term = str(query[start..i]);
            if letters && term.len >= 4 {
                to_lower(term[..]);
                if ends_with(term, "es") { term.resize(term.len - 2, 0); }
                else if ends_with(term, "s") && !ends_with(term, "ss") { term.resize(term.len - 1, 0); }
            }
            if all.len > 0 { all.append(" AND "); any.append(" OR "); }
            format(all, "\"", term[..], "\" *");
            format(any, "\"", term[..], "\" *");
        }
        start = i + 1;
        letters = true;
        found = false;
    }
    if all.len == 0 {
        all.push('"');
        for c in query { if c != '"' { all.push(c); } }
        all.append("\" *");
        any.append(all[..]);
    }
}

const BY_ID = "SELECT id,title,strftime('%m%d%H%M',updated,'unixepoch','localtime'),'1.00','' FROM docs WHERE instr(lower(id),lower(?1))>0 ORDER BY updated DESC,id ASC LIMIT ?2";
const BY_CONTENT = """
SELECT id,title,strftime('%m%d%H%M',updated,'unixepoch','localtime'),
  printf('%.2f',-bm25(docs,10.0,1.0)),snippet(docs,1,'[',']',' … ',18)
FROM docs WHERE docs MATCH ?1
ORDER BY bm25(docs,10.0,1.0),updated DESC,id ASC LIMIT ?2
""";

fn select_rows(db: u64, query: const u8[:], limit: i64, by_id: bool, out: u8[>..]&, hits: u8[..128][>..]&) -> bool {
    let stmt = sqlite::prepare(db, if by_id { BY_ID } else { BY_CONTENT });
    if stmt == 0 { return false; }
    defer sqlite::finalize(stmt);
    if !sqlite::bind(stmt, 1, query) || sqlite::bind_i64(stmt, 2, limit) != 0 { return false; }
    loop {
        let status = sqlite::step(stmt);
        if status == sqlite::DONE { return true; }
        if status != sqlite::ROW { return false; }
        var id: u8[>..] = [];
        var title: u8[>..] = [];
        var stamp: u8[>..] = [];
        var score: u8[>..] = [];
        var snippet: u8[>..] = [];
        if !sqlite::text(stmt, 0, id) || !sqlite::text(stmt, 1, title) || !sqlite::text(stmt, 2, stamp) ||
           !sqlite::text(stmt, 3, score) || !sqlite::text(stmt, 4, snippet) || stamp.len != 8 { return false; }
        var key: u8[..128] = "";
        if id.len > key.cap { return false; }
        key.append(id[..]);
        hits.push(key);
        format(out, id[..], " (score: ", score[..], ")  ");
        if !session_registry::stamp(out, stamp) { return false; }
        format(out, "\n  ", if trim(title[..]).len == 0 { "(untitled)" } else { title[..] }, "\n  ", snippet[..], "\n");
        if out.len > 16777216 { return false; }
    }
}
