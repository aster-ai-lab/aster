// One trace per line. The leading '.' also represents the empty trace.
import std;
import os;
import ktui;
import aster_tui;
import aster_acp_client;
import aster_core;
import aster_server.transport;
import aster_server.websocket;

fn replay(trace: const u8[:], output: u8[>..]&) {
    var chat = tui::Chat { .. };
    var client = acpclient::Client { active: true, .. };
    var draft = tui::Editor { .. };
    for event in trace {
        if event == 'G' {
            tui::handle_paste(chat, draft, "e\xcc\x81");
            if chat.note.len != 0 { exit(2); }
            continue;
        }
        var key = ktui::KeyEvent { code: ktui::KeyCode.Enter, .. };
        if event == 'A' { key.code = ktui::KeyCode.Char { ch: 'a' }; }
        else if event == 'X' { key.code = ktui::KeyCode.Char { ch: 'e' }; }
        else if event == 'I' { key.code = ktui::KeyCode.Char { ch: 0x754c }; }
        else if event == 'L' { key.code = ktui::KeyCode.Left; }
        else if event == 'R' { key.code = ktui::KeyCode.Right; }
        else if event == 'B' { key.code = ktui::KeyCode.Backspace; }
        else if event == 'D' { key.code = ktui::KeyCode.Delete; }
        else if event == 'U' { key.code = ktui::KeyCode.Up; }
        else if event == 'P' || event == 'S' {
            key.code = ktui::KeyCode.Char { ch: if event == 'P' { 'u' } else { 'k' } };
            key.modifiers = ktui::CONTROL;
        }
        else if event != 'E' { exit(3); }
        if !tui::handle_key(chat, client, draft, key) { exit(4); }
    }
    if !client.active || chat.stopping || chat.done || chat.queue_paused || chat.history.len != 0 { exit(5); }
    let mode = if chat.queue_mode == .Selected { "selected" }
        else if chat.queue_mode == .Editing { "editing" } else { "composer" };
    format(output, ".", trace, "\t", draft.cursor, "\t", draft.text[..], "\t");
    for index in tui::queue_count(chat) {
        if index > 0 { output.push('|'); }
        output.append(tui::queue_text(chat, index));
    }
    format(output, "\t", mode);
    if chat.queue_mode != .Composer { format(output, ":", chat.queue_index + 1); }
    output.push('\n');
}

// The same table slot and OS handle are reused. A pending reply retains
// its generation even if the original socket has already disappeared.
fn route(trace: const u8[:], output: u8[>..]&) {
    wire::enabled = true;
    wire::retire(0);
    wire::serial = 0;
    var pending: u8[>..] = [];
    var owner = 0;
    var source = 0;
    var target = 0;
    let scalar = "\"rpc,中\"";
    for event in trace {
        if contains("HQBD", event) {
            if wire::peers[0].socket != 0 { continue; }
            wire::register(0, 1, 0);
            let query = if event == 'Q' || event == 'B' { "server-key=a%2Bb" } else { "" };
            let header = if event == 'H' { "Bearer a+b" } else if event == 'B' { "Bearer b" } else { "" };
            if agentws::authorization(query, header, "a+b") == 101 {
                wire::manage(agent::Event { kind: agentws::OPENED, owner: 0, .. }, "a+b");
            } else { wire::retire(0); }
        } else if event == 'C' { wire::retire(0); }
        else if event == 'N' {
            if !wire::peers[0].ready || pending.len != 0 { continue; }
            let client = wire::begin(0);
            owner = wire::incoming;
            pending = wire::request_id(scalar);
            wire::finish(0, client);
        } else if event == 'R' {
            source = owner;
            target = 0;
            if pending.len == 0 { continue; }
            let header = "{\"jsonrpc\":\"2.0\",\"id\":";
            let suffix = ",\"result\":{}}";
            let message = str(header, pending[..], suffix);
            var decoded: u8[>..] = [];
            let recipient = wire::reply_target(pending, message, decoded);
            if recipient != owner || decoded[..] != str(header, scalar, suffix)[..] { exit(6); }
            if policy::agent_recipient(wire::peers[0].ready, recipient, wire::peers[0].generation) {
                target = wire::peers[0].generation;
            }
            pending.clear();
            owner = 0;
        } else { exit(7); }
    }
    if wire::notifications != wire::peers[0].generation || wire::incoming != 0 { exit(8); }
    format(output, "@", trace, "\t", wire::serial, "\t", wire::notifications, "\t", owner, "\t", source, "\t", target, "\n");
}

fn main() {
    var data: u8[>..] = [];
    var output: u8[>..] = [];
    read_stdin(data);
    for line in split(data[..], '\n') {
        if line.len == 0 { continue; }
        if line[0] == '@' { route(line[1..], output); continue; }
        if line[0] != '.' { exit(1); }
        replay(line[1..], output);
    }
    write_stdout(output);
}
