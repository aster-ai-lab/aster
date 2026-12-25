import std;
import os;
import json;
import aster_json;
import aster_core;
import aster_protocol;
import aster_release;
import aster_sdk;

fn sleep_request(raw: const u8[:]) -> bool {
    var table: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let root, err = json::parse(raw, table, bytes);
    let call = json::member(json::member(root, "params"), "toolCall");
    let input = json::member(call, "rawInput");
    return err.len == 0 && value::text(root, "method") == "session/request_permission" &&
        value::text(call, "title") == "bash" && value::text(input, "command") == "sleep 30";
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
    let owner = sdk::session(app);
    if !sdk::restrict_tools(app, owner, "[\"bash\"]") { exit(13); }
    var host = protocol::Host { .. };
    if !protocol::from_manifest(app, owner, manifest, host) { exit(4); }
    let id = protocol::Identity { artifact: host.artifact[..], session: host.session[..], run: "cancel-1" };
    let start = str("{\"action\":\"start\",\"request\":{\"schema\":\"", protocol::START,
        "\",\"request_id\":\"launch\",\"identity\":", protocol::encode(id)[..],
        ",\"prompt\":", value::quoted(prompt)[..], "}}");
    let cancel = str("{\"action\":\"cancel\",\"request\":{\"schema\":\"", protocol::CANCEL,
        "\",\"request_id\":\"stop\",\"identity\":", protocol::encode(id)[..], ",\"reason\":\"test\"}}");
    var first: u8[>..] = [];
    var stopped: u8[>..] = [];
    if !protocol::execute(app, host, start, first) { exit(5); }
    var elapsed = -1;
    while app.sessions[owner].active {
        let event, ready = sdk::stream(app);
        if !ready { continue; }
        if event.kind == agent::REQUEST { sdk::confirm_tool_use(app, owner, event.key, sleep_request(event.data)); }
        if event.kind != agent::EXECUTION_STARTED || event.data != "bash" { continue; }
        sleep_ms(200);
        let before = clock_ns();
        if !protocol::execute(app, host, cancel, stopped) { exit(6); }
        elapsed = (clock_ns() - before) / 1000000;
    }
    var replay: u8[>..] = [];
    var page: u8[>..] = [];
    if elapsed < 0 || !protocol::execute(app, host, cancel, replay) || app.sessions[owner].active { exit(7); }
    if !protocol::event_page_for(app, host, id, -1, 64, page) { exit(8); }
    print("{\"start\":", start[..], ",\"initial\":", first[..], ",\"command\":", cancel[..],
        ",\"receipt\":", stopped[..], ",\"page\":", page[..], ",\"replay\":", replay[..], ",\"cancel_ms\":", elapsed, "}");
    sdk::close(app);
}
