// Render a complete local replay before opening any destination. A partial
// export would silently discard tool summaries or expose a rewound prompt.
namespace transcript_export;
import std;
import .auth_cache;
import os;
import .options;
import path;
import json;
import text.unicode;
import aster_json;
import aster_core.config_paths;
import aster_core.store_files;
import aster_core.store;
import .usage_command;

const USAGE = "aster export [OPTIONS] <SESSION_ID> [OUTPUT]";

fn run(start: i32) -> i32 {
    var id: u8[>..] = [];
    var output: u8[>..] = [];
    var count = 0;
    var literal = false;
    var clipboard = false;
    var index = start as i64;
    var global = cli::Global { .. };
    while index < arg_count() {
        var token: u8[>..] = [];
        arg(index, token);
        index++;
        if !literal && token[..] == "--" { literal = true; continue; }
        if !literal && (token[..] == "-h" || token[..] == "--help") {
            return cli::command_help(.Export);
        }
        if !literal {
            let status = cli::global_option(global, token, index, USAGE);
            if status == 0 { continue; }
            if status > 0 { return status; }
        }
        if !literal && (token[..] == "--clipboard" || token[..] == "-c") {
            if clipboard { return cli::argument_error("the argument '--clipboard' cannot be used multiple times", USAGE); }
            clipboard = true;
            continue;
        }
        if count >= 2 || (!literal && token.len > 1 && token[0] == '-') {
            write_stderr(str("error: unexpected argument '", token[..], "' found\n\nUsage: ", USAGE,
                "\n\nFor more information, try '--help'.\n"));
            return 2;
        }
        if count == 0 { id.append(token[..]); } else { output.append(token[..]); }
        count++;
    }
    if count == 0 {
        write_stderr("error: the following required arguments were not provided:\n  <SESSION_ID>\n\nUsage: aster export <SESSION_ID> [OUTPUT]\n\nFor more information, try '--help'.\n");
        return 2;
    }
    if clipboard && count == 1 {
        write_stderr("Error: Clipboard export is not supported. Specify an output path or use stdout.\n");
        return 1;
    }
    account::startup();
    var replay = Document { .. };
    let error = read(replay, id);
    if error.len != 0 {
        write_stderr(str("Error: ", error, "\n"));
        return 1;
    }
    let document = trim_end(replay.markdown[..]);
    if document.len == 0 {
        write_stderr(str("Error: Session '", id[..], "' has no conversation content to export\n"));
        return 1;
    }
    if count == 1 { write_stdout(document); write_stdout("\n"); return 0; }
    var expanded: u8[>..] = [];
    if output[..] == "~" || starts_with(output, "~/") {
        let home = config::home();
        if home.len == 0 { write_stderr("Error: Cannot expand home directory.\n"); return 1; }
        if output.len == 1 { expanded.append(home[..]); }
        else { path::join(home, output[2..], expanded); }
    } else { expanded.append(output[..]); }
    let parent = path::dir(expanded);
    if !is_dir(parent) && !os::make_dir_all(parent) {
        write_stderr(str("Error: Failed to create ", parent, "\n"));
        return 1;
    }
    if !store::write_private(expanded, document) {
        write_stderr(str("Error: Failed to write ", expanded[..], "\n"));
        return 1;
    }
    write_stderr(str("Conversation exported to ", expanded[..], "\n"));
    return 0;
}

// Project both stores to the exact same sequence of user-visible text.
// Never include model requests, provider configuration or raw tool inputs.
root struct Document {
    workspace: u8[>..] = [],
    title: u8[>..] = [],
    markdown: u8[>..] = [],
    messages: u8[>..] = [],
    count: i64 = 0,
    assistant: bool = false,
    sharing: bool = false,
}

fn add(doc: Document&, id: const u8[:], assistant: bool, text: const u8[:]) -> bool {
    if text.len == 0 || (assistant && !doc.assistant && trim(text).len == 0) { return true; }
    if !assistant || !doc.assistant {
        if doc.markdown.len > 0 { doc.markdown.append("\n\n"); }
        doc.markdown.append(if assistant { "## Assistant\n\n" } else { "## User\n\n" });
    }
    doc.markdown.append(text);
    doc.assistant = assistant;
    if doc.sharing {
        let update = str("{\"method\":\"session/update\",\"params\":{\"sessionId\":", value::quoted(id),
            ",\"update\":{\"sessionUpdate\":\"", if assistant { "agent_message_chunk" } else { "user_message_chunk" },
            "\",\"content\":{\"type\":\"text\",\"text\":", value::quoted(text), "}}}}");
        if doc.count > 0 { doc.messages.push(','); }
        format(doc.messages, "{\"content\":", value::quoted(update), "}");
    }
    doc.count++;
    return doc.markdown.len <= store::MAX_HISTORY && doc.messages.len <= store::MAX_HISTORY;
}

// Only use ACP's committed, workspace-bound history. A bad binding, a newer
// completed turn, or an unsupported item must not fall back to a stale file.
fn interactive(doc: Document&, id: const u8[:], folder: const u8[:]) -> bool {
    var raw: u8[>..] = [];
    var facts: u8[>..] = [];
    if !store::read_bounded(config::join_path(folder, "history.k.json"), store::MAX_HISTORY, raw) ||
       !store::read_bounded(config::join_path(folder, str(id, ".jsonl")), store::MAX_HISTORY, facts) ||
       !unicode::valid_utf8(raw) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let view, invalid = json::parse(raw, nodes, decoded);
    let offset = value::number(json::member(view, "facts"), "bytes", -1);
    if invalid.len != 0 || value::text(view, "schema") != "aster.k.history.v1" || value::text(view, "id") != id ||
       offset < 0 || !store::bound(view, facts) || store::newer(facts[offset..]) { return false; }
    let messages = json::member(view, "messages");
    guard messages else { return false; }
    if !value::is_array(messages) { return false; }
    json::each(messages) { item =>
        if !visible(doc, id, item) { return false; }
    }
    return true;
}

fn visible(doc: Document&, id: const u8[:], item: json::Node?) -> bool {
    let role = value::text(item, "role");
    if doc.sharing && role == "tool" { return true; }
    if role != "user" && role != "assistant" { return false; }
    if !doc.sharing && json::member(item, "tool_calls") { return false; }
    let content = json::member(item, "content");
    if !doc.sharing {
        let _, plain = json::as_string(content);
        if !plain { return false; }
    }
    let text = store::text_content(content);
    if role == "assistant" {
        if !add(doc, id, true, text) { return false; }
    } else {
        let previous = without_context(text, "fork-context");
        let visible = without_context(previous, "resume-context");
        if !add(doc, id, false, visible) { return false; }
    }
    return true;
}

fn read(doc: Document&, id: const u8[:], workspace: const u8[:] = "") -> const u8[:] {
    let directory = usagecommand::locate(id);
    if directory.len == 0 { return "Session not found."; }
    var raw: u8[>..] = [];
    if !store::read_bounded(config::join_path(directory, "summary.json"), 4194304, raw) ||
       !unicode::valid_utf8(raw) { return "Cannot read session summary."; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let summary, err = json::parse(raw, nodes, decoded);
    let info = json::member(summary, "info");
    let work = value::text(info, "cwd");
    // Legacy exports may have only an empty summary. Never use it to
    // authorize a workspace read. Each updates.jsonl record still binds id.
    let legacy = workspace.len == 0 && value::fields(summary, " ");
    if err.len > 0 || (!legacy && (value::text(info, "id") != id || !path::is_abs(work) ||
       (workspace.len != 0 && workspace != work))) { return "Session and workspace do not match."; }
    doc.workspace.append(work);
    let title = trim(value::text(summary, "generated_title"));
    doc.title.append(if title.len > 0 { title } else { value::text(summary, "session_summary") });
    let root = config::join_path(work, ".aster");
    var folder: u8[>..] = [];
    if !legacy && store::locate(root, work, id, folder) && stat_kind(config::join_path(folder, "history.k.json"), false) != 0 {
        if !interactive(doc, id, folder) { return "Cannot verify a complete text conversation for this session."; }
        return "";
    }
    let updates = config::join_path(directory, "updates.jsonl");
    if stat_kind(updates, false) == 0 {
        if folder.len > 0 && value::number(summary, "num_messages", -1) == 0 { return ""; }
        return "Session transcript not found.";
    }
    var data: u8[>..] = [];
    if !store::read_bounded(updates, store::MAX_HISTORY, data) || !unicode::valid_utf8(data) {
        return "Cannot read the session transcript within the local history limit.";
    }
    each_split(data[..], '\n') { line =>
        if trim(line).len > 0 && !append(line, id, doc) { return "Unsupported or invalid session update."; }
    }
    return "";
}

fn append(line: const u8[:], id: const u8[:], doc: Document&) -> bool {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let record, error = json::parse(line, nodes, strings);
    let params = json::member(record, "params");
    if error.len > 0 || value::text(record, "method") != "session/update" ||
       value::text(params, "sessionId") != id { return false; }
    let update = json::member(params, "update");
    let kind = value::text(update, "sessionUpdate");
    if kind == "usage_update" {
        return value::number(update, "used", -1) >= 0 && value::number(update, "size", -1) >= 0;
    }
    if kind == "agent_thought_chunk" || kind == "available_commands_update" ||
       kind == "current_mode_update" || kind == "plan" { return true; }
    if kind != "user_message_chunk" && kind != "agent_message_chunk" { return false; }
    let content = json::member(update, "content");
    let text, valid = json::as_string(json::member(content, "text"));
    if !valid || value::text(content, "type") != "text" { return false; }
    if text.len == 0 { return true; }
    let meta = json::member(update, "_meta");
    if kind == "agent_message_chunk" {
        if value::flag(meta, "asterGoalStatus") { return false; }
        return add(doc, id, true, text);
    }
    let info = json::member(content, "_meta");
    if json::member(info, "combinedDisplayTexts") || find(text, "<command-name>") >= 0 ||
       starts_with(text, "# /") || value::flag(meta, "hideFromScrollback") { return false; }
    let previous = without_context(text, "fork-context");
    let prompt = without_context(previous, "resume-context");
    if prompt.len == 0 { return true; }
    let display, override = json::as_string(json::member(info, "displayText"));
    return add(doc, id, false, if override { display } else { prompt[..] });
}

fn without_context(text: const u8[:], tag: const u8[:]) -> u8[>..] {
    let open = str("<", tag, ">");
    let close = str("</", tag, ">");
    let start = find(text, open);
    if start >= 0 {
        let body = start + open.len;
        let at = find(text[body..], close);
        if at >= 0 { return str(text[..start], trim_start(text[body+at+close.len..])); }
    }
    return str(text);
}
