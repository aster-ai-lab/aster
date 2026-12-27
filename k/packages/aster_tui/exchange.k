namespace tui;
import std;
import os;
import path;
import aster_os;
import base64;
import term;
import text.unicode;
import text.shell;
import aster_core.config_paths;
import aster_core.store_files;
import .editor;
import .terminal;
import .turn;

enum ExternalProgram { Closed, Editor, Pager, Configuration, Definition }

fn reply_text(entries: const TurnBlock[:], history: const u8[:], number: i64) -> const u8[:] {
    var remaining = number;
    var at = entries.len;
    while at > 0 {
        at--;
        let row = entries[at];
        if row.role != .Assistant || row.end <= row.start { continue; }
        remaining--;
        if remaining == 0 { return history[row.start..row.end]; }
    }
    return "";
}

// Export only conversation content. Diagnostics and permission details have no
// role in the Markdown document.
fn conversation(entries: const TurnBlock[:], history: const u8[:]) -> u8[>..] {
    var text: u8[>..] = [];
    for row in entries {
        if row.role != .User && row.role != .Assistant { continue; }
        let body = history[row.start..row.end];
        if trim(body).len == 0 { continue; }
        if text.len > 0 { text.push('\n'); }
        text.append(if row.role == .User { "## User\n\n" } else { "## Assistant\n\n" });
        text.append(body);
        if body[body.len - 1] != '\n' { text.push('\n'); }
    }
    return text;
}

fn copy_arguments(raw: const u8[:]) -> i64, const u8[:] {
    let head, tail, _ = split_once(raw, ' ');
    if head.len == 0 { return 1, raw; }
    for c in head { if c < '0' || c > '9' { return 1, raw; } }
    var number = 0;
    for c in head {
        if number > 100000000 { return 0, ""; }
        number = number * 10 + (c - '0');
    }
    return number, trim(tail);
}

fn publish_new(file: const u8[:], data: const u8[:]) -> bool {
    return store::publish_new(file, data);
}

fn save_text(text: const u8[:], file: const u8[:], work: const u8[:]) -> const u8[:] {
    if file.len == 0 {
        if text.len > 4194304 { return "Too large for the clipboard. Specify an output file."; }
        var request = str("\x1b]52;c;");
        base64::encode(request, text);
        request.push(7);
        if !term::write(request) { return "Clipboard request failed"; }
        return "Clipboard request sent (OSC 52)";
    }
    for byte in file { if byte < 32 || byte == 127 { return "Invalid output file name"; } }
    let destination = output_path(file, work);
    if destination.len == 0 { return "No home directory for export"; }
    if stat_kind(destination, false) != 0 { return "Output path already exists. Choose a new file."; }
    if !publish_new(destination, text) { return "Cannot write output file"; }
    return "Saved to file";
}

fn output_path(file: const u8[:], work: const u8[:]) -> u8[>..] {
    var destination: u8[>..] = [];
    if starts_with(file, "~/") {
        let home = config::home();
        if home.len > 0 { path::join(home, file[2..], destination); }
    } else if path::is_abs(file) || work.len == 0 { destination.append(file); }
    else { path::join(work, file, destination); }
    return destination;
}

// /export replaces a regular file. /copy preserves its create-only contract.
fn export_text(text: const u8[:], file: const u8[:], work: const u8[:]) -> u8[>..] {
    for byte in file { if byte < 32 || byte == 127 { return str("Invalid output file name"); } }
    let destination = output_path(file, work);
    if destination.len == 0 { return str("No home directory for export"); }
    let last = if text.len > 0 && text[text.len - 1] == '\n' { text.len - 1 } else { text.len };
    if !store::write_private(destination, text[..last]) { return str("Failed to write transcript: ", file); }
    return str("Conversation exported to ", file);
}

fn program_arguments(program: const u8[:], file: const u8[:]) -> u8[>..] {
    var args: u8[>..] = [];
    if file.len == 0 || contains(file, 0) || contains(program, 0) { return args; }
    // An exact executable path (including spaces or Windows separators) wins.
    if file_exists(program) {
        args.append(program);
        args.push(0);
    } else {
        var words = shell::Words { buf: [], spans: [] };
        if !shell::split(program, words) || words.spans.len == 0 { return args; }
        for span in words.spans {
            if span.len == 0 { args.clear(); return args; }
            args.append(words.buf[span.start..span.start + span.len]);
            args.push(0);
        }
    }
    args.append(file);
    args.push(0);
    args.push(0);
    return args;
}

fn program_name(kind: ExternalProgram) -> u8[>..] {
    var name: u8[>..] = [];
    if kind == .Pager { env("PAGER", name); return name; }
    if env("VISUAL", name) && name.len > 0 { return name; }
    if env("EDITOR", name) && name.len > 0 { return name; }
    var platform: u8[>..] = [];
    name.append(if host_os(platform) && platform[..] == "windows" { "notepad.exe" } else { "vi" });
    return name;
}

// Suspend the UI before calling this function. The program receives one
// filename and inherits the terminal. The prompt never appears in argv.
fn run_program(kind: ExternalProgram, program: const u8[:], history: const u8[:], draft: Editor&, directory: u8[>..]&) -> const u8[:] {
    if !os::create_temp_dir("aster-tui-", directory) { return "Cannot create temporary directory"; }
    let file = config::join_path(directory, if kind == .Editor { "prompt.txt" } else { "transcript.txt" });
    if !store::write_private(file, if kind == .Editor { draft.text[..] } else { history }) {
        return "Cannot write temporary file";
    }
    let argv = program_arguments(program, file);
    if argv.len == 0 { return "Invalid editor or pager command"; }
    let result = foreground_exit(argv);
    if result < 0 { return if kind == .Pager { "Could not open transcript" } else { "Cannot start editor or pager" }; }
    if result != 0 { return if kind == .Pager { "Could not open transcript" } else { "Editor or pager exited with an error" }; }
    if kind == .Pager { return "Transcript closed"; }
    var raw: u8[>..] = [];
    if !store::read_bounded(file, 4194304, raw) { return "Cannot load draft or file exceeds 4 MiB"; }
    var text: u8[>..] = [];
    for c, i in raw {
        if c == '\r' && i + 1 < raw.len && raw[i + 1] == '\n' { continue; }
        text.push(c);
    }
    if text.len > 0 && text[text.len - 1] == '\n' { text.pop(); }
    var next = Editor { .. };
    if !edit_insert(next, text) { return "Invalid draft from editor"; }
    draft.text.clear();
    draft.text.append(next.text[..]);
    draft.cursor = draft.text.len;
    draft.preferred_col = -1;
    draft.recall = -1;
    return if draft.text.len == 0 { "Editor closed" } else { "Edited draft ready. Review before sending." };
}
