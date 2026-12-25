import std;
import os;
import json;
import aster_json;
import aster_core;
import aster_protocol;
import aster_release;
import aster_sdk;
import aster_moli;
import sync;

fn check_page(address: const u8[:]) -> bool {
    var browser: u8[>..] = [];
    if !env("ASTER_MOLI_EXECUTABLE", browser) || !moli::local_origin(address) { return false; }
    let opts = moli::Options { browser_path: browser[..], auto_download_moli: false, .. };
    let req = moli::Request { address: address, allow_loopback: true, timeout_ms: 10000, .. };
    var html: u8[>..] = [];
    if !sdk::render_moli(opts, req, sync::cancel_token_none(), html) { return false; }
    let _, tail, found = split_once(html[..], "<p id=\"result\">");
    let code, _, closed = split_once(tail, "</p>");
    return found && closed && code.len > 0 && code.len <= 64 && write_file("data/result.txt", code);
}

fn check_runtime(expected: const u8[:]) -> bool {
    let opts = moli::Options { auto_download_moli: false, .. };
    let info = sdk::moli_runtime_info(opts);
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let record, err = json::parse(info, nodes, decoded);
    if err.len > 0 || value::text(record, "version") != sdk::default_moli_version() ||
       value::text(record, "executable") != expected || value::text(record, "target") != moli::target()[..] ||
       value::flag(record, "packaged") || value::flag(record, "auto_download") { return false; }
    let token = sync::cancel_token_none();
    var file: u8[>..] = [];
    var bytes: u8[>..] = [];
    if !sdk::ensure_moli(opts, 5000, token, file) || file[..] != expected ||
       !read_file(file, bytes) || !write_file(file, "modified") { return false; }
    file.clear();
    return !sdk::ensure_moli(opts, 5000, token, file) && write_file("data/result.txt", bytes);
}

fn intended(raw: const u8[:], code: const u8[:], reading: bool) -> bool {
    var table: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let root, err = json::parse(raw, table, bytes);
    let call = json::member(json::member(root, "params"), "toolCall");
    let input = json::member(call, "rawInput");
    if err.len > 0 || value::text(root, "method") != "session/request_permission" { return false; }
    if reading { return value::text(call, "title") == "read" && value::text(input, "file_path") == "data/result.txt"; }
    if code.len == 0 { return false; }
    for c in code {
        if (c < 'a' || c > 'z') && (c < 'A' || c > 'Z') && (c < '0' || c > '9') { return false; }
    }
    if value::text(call, "title") == "bash" {
        return value::text(input, "command") == str("test -f parcel.txt && grep -Fxq ", code, " parcel.txt")[..];
    }
    return value::text(call, "title") == "write" && value::text(input, "file_path") == "parcel.txt" &&
        value::text(input, "content") == code;
}

fn stable_page(data: const u8[:]) -> u8[>..] {
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let page, err = json::parse(data, nodes, bytes);
    guard page else { return str(""); }
    if err.len > 0 { return str(""); }
    var out: u8[>..] = [];
    json::each(page) { field =>
        if field.key != "observed_at_ms" {
            json::format_key(out, field.key);
            value::write(out, field);
        }
    }
    return out;
}

fn next_cursor(data: const u8[:]) -> i64 {
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let page, issue = json::parse(data, nodes, bytes);
    if issue.len > 0 { return -1; }
    return value::number(page, "next_after_event_sequence", -1);
}

fn main() {
    if sdk::program_worker() { return; }
    var workspace: u8[>..] = [];
    var config: u8[>..] = [];
    var source: u8[>..] = [];
    var prompt: u8[>..] = [];
    if !cwd(workspace) || !env("ASTER_CONFIG", config) || !read_file("../asset.acl", source) ||
       !read_file("../prompt.txt", prompt) { exit(1); }
    var manifest = release::Manifest { .. };
    if !release::admit(source, manifest) { exit(2); }
    var app = sdk::Agent { .. };
    if !sdk::create(app, workspace, config, "kimi-03/k3.2-flash") { exit(3); }
    var code: u8[>..] = [];
    let mutation = read_file("../write.txt", code);
    let owner = sdk::session(app);
    var expected: u8[>..] = [];
    var address: u8[>..] = [];
    let rendering = read_file("../render.txt", address);
    if rendering && !check_page(address) { exit(21); }
    let checking = read_file("../moli.txt", expected);
    let reading = rendering || checking;
    if checking && !check_runtime(expected) { exit(20); }
    let scope = if reading { "[\"read\"]" } else if mutation { "[\"write\",\"bash\"]" } else { "[]" };
    if !sdk::restrict_tools(app, owner, scope) { exit(13); }
    var host = protocol::Host { .. };
    if !protocol::from_manifest(app, owner, manifest, host) { exit(4); }
    let id = protocol::Identity { artifact: host.artifact[..], session: host.session[..], run: "live-1" };
    let command = str("{\"action\":\"start\",\"request\":{\"schema\":\"", protocol::START,
        "\",\"request_id\":\"launch\",\"identity\":", protocol::encode(id)[..],
        ",\"prompt\":", value::quoted(prompt)[..], "}}");
    var first: u8[>..] = [];
    if !protocol::execute(app, host, command, first) { exit(5); }
    while app.sessions[owner].active {
        let event, ready = sdk::stream(app);
        if ready && event.kind == agent::REQUEST { sdk::confirm_tool_use(app, owner, event.key, intended(event.data, code, reading)); }
    }
    var replay: u8[>..] = [];
    var page: u8[>..] = [];
    if !protocol::execute(app, host, command, replay) || app.sessions[owner].active { exit(6); }
    if !protocol::event_page_for(app, host, id, -1, 64, page) { exit(7); }
    var changes: u8[>..] = [];
    var checkpoint: u8[>..] = [];
    let collision = read_file("../checkpoint.txt", checkpoint);
    if mutation || collision {
        var original: u8[>..] = [];
        if !sdk::settle_memory(app) || (mutation && !protocol::change_set_for(app, host, id, original)) { exit(8); }
        var head: u8[>..] = [];
        if !protocol::event_page_for(app, host, id, -1, 1, head) { exit(17); }
        var cursor = next_cursor(head);
        let final_cursor = next_cursor(page);
        if cursor != 0 || final_cursor <= cursor || final_cursor >= 64 { exit(18); }
        format(changes, ",\"pages\":[", head[..]);
        if !sdk::save(app, owner) || !sdk::close_session(app, owner) { exit(9); }
        let restored = sdk::resume_session(app, id.session);
        if !sdk::restrict_tools(app, restored, scope) { exit(14); }
        var reopened = protocol::Host { .. };
        if !protocol::from_manifest(app, restored, manifest, reopened) { exit(10); }
        loop {
            var part: u8[>..] = [];
            if !protocol::event_page_for(app, reopened, id, cursor, 3, part) { exit(19); }
            format(changes, ",", part[..]);
            let next = next_cursor(part);
            if cursor == final_cursor { break; }
            if next <= cursor || next > final_cursor { exit(20); }
            cursor = next;
        }
        changes.push(']');
        var saved_page: u8[>..] = [];
        if !protocol::event_page_for(app, reopened, id, -1, 64, saved_page) ||
           stable_page(page).len == 0 || stable_page(saved_page)[..] != stable_page(page)[..] { exit(16); }
        if collision {
            let conflict = str("{\"action\":\"recover\",\"request\":{\"schema\":\"", protocol::RECOVER,
                "\",\"request_id\":\"recover\",\"identity\":", protocol::encode(id)[..],
                ",\"checkpoint_run_id\":", value::quoted(checkpoint)[..], "}}");
            var parsed = protocol::Command { .. };
            if !protocol::decode(conflict, parsed) { exit(15); }
            var refused: u8[>..] = [];
            let rejected = !protocol::execute(app, reopened, conflict, refused) && refused.len == 0 && !app.sessions[restored].active;
            format(changes, ",\"conflict_rejected\":", rejected);
        } else {
            changes.append(",\"changes\":");
            var recovered: u8[>..] = [];
            let query = str("{\"schema\":\"", protocol::CHANGE_REQUEST, "\",\"identity\":", protocol::encode(id)[..], "}");
            if !protocol::change_set(app, reopened, query, recovered) || original[..] != recovered[..] { exit(11); }
            changes.append(recovered);
        }
        var second: u8[>..] = [];
        if !protocol::execute(app, reopened, command, second) || app.sessions[restored].active ||
             find(second, "\"replayed\":true") < 0 { exit(12); }
    }
    print("{\"command\":", command[..], ",\"receipt\":", first[..], ",\"page\":", page[..], ",\"replay\":", replay[..], changes[..], "}");
    sdk::close(app);
}
