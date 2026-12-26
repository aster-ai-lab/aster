// Render a complete local replay before opening any destination. A partial
// export would silently discard tool summaries or expose a rewound prompt.
namespace transcript_export;
import std;
import os;
import .options;
import path;
import json;
import text.unicode;
import aster_json;
import aster_core.config_paths;
import aster_core.store_files;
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
    let directory = usagecommand::locate(id);
    let updates = config::join_path(directory, "updates.jsonl");
    if directory.len == 0 || stat_kind(updates, false) == 0 {
        write_stderr(str("Error: Session '", id[..], "' not found.\n"));
        return 1;
    }
    var raw: u8[>..] = [];
    if !store::read_bounded(updates, store::MAX_HISTORY, raw) || !unicode::valid_utf8(raw) {
        write_stderr("Error: Cannot read the session transcript within the local history limit.\n");
        return 1;
    }
    var markdown: u8[>..] = [];
    var assistant = false;
    var number = 0;
    each_split(raw[..], '\n') { line =>
        number++;
        if trim(line).len > 0 && !append(line, id, markdown, assistant) {
            write_stderr(str("Error: Unsupported or invalid session update at line ", number,
                ". Only text conversation exports are supported.\n"));
            return 1;
        }
    }
    let document = trim_end(markdown[..]);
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
    if !write_file(expanded, document) {
        write_stderr(str("Error: Failed to write ", expanded[..], "\n"));
        return 1;
    }
    write_stderr(str("Conversation exported to ", expanded[..], "\n"));
    return 0;
}

fn append(line: const u8[:], id: const u8[:], out: u8[>..]&, assistant: bool&) -> bool {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let record, error = json::parse(line, nodes, strings);
    let params = json::member(record, "params");
    if error.len > 0 || value::text(record, "method") != "session/update" ||
       value::text(params, "sessionId") != id { return false; }
    let update = json::member(params, "update");
    let kind = value::text(update, "sessionUpdate");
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
        if !assistant {
            if trim(text).len == 0 { return true; }
            if out.len > 0 { out.append("\n\n"); }
            out.append("## Assistant\n\n");
            assistant = true;
        }
        out.append(text);
        return true;
    }
    let info = json::member(content, "_meta");
    if json::member(info, "combinedDisplayTexts") || find(text, "<command-name>") >= 0 ||
       starts_with(text, "# /") || value::flag(meta, "hideFromScrollback") { return false; }
    let previous = without_context(text, "fork-context");
    let prompt = without_context(previous, "resume-context");
    if prompt.len == 0 { return true; }
    let display, override = json::as_string(json::member(info, "displayText"));
    if out.len > 0 { out.append("\n\n"); }
    out.append("## User\n\n");
    out.append(if override { display } else { prompt[..] });
    assistant = false;
    return true;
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
