import std;
import os;
import channel;
import json;
import aster_core;
import aster_sdk;
import aster_packages;
import .dispatch;

fn inspect_history(app: const sdk::Agent&, id: i64, last: u8[>..]&) -> i64 {
    var data: u8[>..] = [];
    if !sdk::history(app, id, data) { return -1; }
    var table: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let items, issue = json::parse(data, table, bytes);
    guard items else { return -1; }
    if issue.len > 0 { return -1; }
    var n = 0;
    var final_text: u8[>..] = [];
    json::each(items) { item =>
        if value::text(item, "role") == "assistant" {
            final_text.clear();
            final_text.append(value::text(item, "content"));
        }
        n++;
    }
    last.clear();
    last.append(final_text[..]);
    return n;
}

fn control_count(app: const sdk::Agent&, id: i64, input: const u8[:]) -> i64 {
    var data: u8[>..] = [];
    if !sdk::history(app, id, data) { return -1; }
    var table: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let items, issue = json::parse(data, table, bytes);
    guard items else { return -1; }
    if issue.len > 0 { return -1; }
    var count = 0;
    json::each(items) { item =>
        if value::text(item, "role") == "user" && value::text(item, "content") == input { count++; }
    }
    return count;
}

fn wait_memory(app: sdk::Agent&, id: i64) -> i64 {
    var calls = 0;
    while app.active > 0 {
        let update, received = sdk::stream(app);
        if !received { continue; }
        if update.kind != agent::EXTRACT_RESULT || update.owner != id { return -1; }
        if update.key != "completed" { return min(-1, update.retention_error); }
        calls += update.usage.calls;
    }
    return calls;
}

fn collect_read(app: sdk::Agent&, id: i64, code: const u8[:]) -> bool {
    var opened = false;
    var ended = false;
    while app.sessions[id].active {
        let item, ready = sdk::stream(app);
        if !ready { continue; }
        if item.owner != id { return false; }
        if item.kind == agent::REQUEST { sdk::confirm_tool_use(app, id, item.key, false); }
        if item.kind == agent::UPDATE {
            if find(item.data, "\"sessionUpdate\":\"tool_call\"") >= 0 { opened = true; }
            if find(item.data, "\"sessionUpdate\":\"tool_call_update\"") >= 0 { ended = true; }
        }
        if item.kind == agent::HOST_TOOL_RESULT {
            return opened && ended && item.key == "completed" && find(item.data, code) >= 0;
        }
    }
    return false;
}

fn direct_steps(app: sdk::Agent&, id: i64) -> i64 {
    var passed = 0;
    let path = "data/result.txt";
    let input = """{"file_path":"data/result.txt"}""";
    var code: u8[>..] = [];
    var out: u8[>..] = [];
    if !read_file("../fixture.txt", code) { exit(40); }
    if sdk::write_file(app, id, path, "code=pending\n", out) { passed = passed | 1; }
    out.clear();
    if sdk::read_file(app, id, path, out) && find(out[..], "code=pending") >= 0 { passed = passed | 2; }
    if sdk::edit_file(app, id, path, "pending", "staged", false, out) { passed = passed | 4; }
    let patch = str("@@ -1 +1 @@\n-code=staged\n+code=", code[..], "\n");
    if sdk::patch_file(app, id, path, patch, out) { passed = passed | 8; }
    out.clear();
    if sdk::ls(app, id, "data", out) && find(out[..], "result.txt") >= 0 { passed = passed | 16; }
    out.clear();
    if sdk::grep(app, id, "^code=", out) && find(out[..], "result.txt") >= 0 { passed = passed | 32; }
    out.clear();
    if sdk::glob(app, id, "data/*.txt", out) && find(out[..], "result.txt") >= 0 { passed = passed | 64; }
    out.clear();
    if sdk::bash(app, id, "cat data/result.txt", out) && find(out[..], code[..]) >= 0 { passed = passed | 128; }
    out.clear();
    if sdk::tool(app, id, "read", input, out) && find(out[..], code[..]) >= 0 { passed = passed | 256; }
    if sdk::governed_tool(app, id, "read", input) && collect_read(app, id, code) { passed = passed | 512; }
    if sdk::tool_with_events(app, id, "read", input) && collect_read(app, id, code) { passed = passed | 1024; }
    if app.sessions[id].totals.calls > 0 { exit(52); }
    return passed;
}

fn memory_fixture(app: const sdk::Agent&, id: i64, initialize: bool) -> bool {
    var code: u8[>..] = [];
    if !read_file("../fixture.txt", code) || !sdk::memory(app, id) { return false; }
    if initialize {
        if !sdk::remember(app, id, str("Redwood parcel code is ", code[..])) ||
           !sdk::remember(app, id, "Redwood parcel code is StaleMango765", "superseded") ||
           !sdk::remember(app, id, "Redwood parcel code is WithdrawnBasil954", "tombstoned") { return false; }
    }
    var visible: u8[>..] = [];
    var stats = sdk::MemoryStats { .. };
    return sdk::memory_stats(app, id, stats) && stats.long_term_count >= 3 &&
        (!initialize || (stats.long_term_count == 3 && stats.recallable == 1)) &&
        sdk::recall(app, id, "Redwood parcel code", 10, visible) && find(visible[..], code[..]) >= 0 &&
        find(visible[..], "StaleMango765") < 0 && find(visible[..], "WithdrawnBasil954") < 0;
}

struct RetrievalEvidence {
    semantic: bool = false,
    hybrid: bool = false,
    coverage: i64 = 0,
    vectors: i64 = 0,
}

fn retrieval_fixture(app: sdk::Agent&, id: i64) -> RetrievalEvidence {
    var evidence = RetrievalEvidence { .. };
    var code: u8[>..] = [];
    var state: u8[>..] = [];
    if !read_file("../fixture.txt", code) || !sdk::workspace_retrieval_status(app, id, state) { return evidence; }
    var table: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let status, issue = json::parse(state, table, bytes);
    if issue.len > 0 || value::text(status, "phase") != "ready" { return evidence; }
    evidence.coverage = value::number(status, "coverage_bps");
    evidence.vectors = value::number(status, "vector_records");
    var found: u8[>..] = [];
    evidence.semantic = sdk::semantic_search(app, id, "REDWOOD_PARCEL", found) &&
        find(found[..], "data/dispatch.rs") >= 0 && find(found[..], code[..]) >= 0;
    found.clear();
    evidence.hybrid = sdk::hybrid_search(app, id, "REDWOOD_PARCEL", found) &&
        find(found[..], "data/dispatch.rs") >= 0 && find(found[..], code[..]) >= 0;
    return evidence;
}

fn inspect_records(list: json::Node?, start: i64) -> i64 {
    guard list else { return -1; }
    if !value::is_array(list) { return -1; }
    var at = start;
    var previous = 0;
    json::each(list) { item =>
        let timestamp = value::number(item, "timestamp_ms", -1);
        if value::number(item, "sequence", -1) != at || timestamp < previous || !json::member(item, "event") { return -1; }
        previous = timestamp;
        at++;
    }
    return at - start;
}

fn inspect_page(raw: const u8[:], start: i64, count: i64, total: i64) -> bool {
    var table: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let page, issue = json::parse(raw, table, bytes);
    return issue.len == 0 && value::number(page, "first_available_sequence", -1) == 0 &&
        value::number(page, "latest_sequence_exclusive") == total &&
        value::number(page, "next_after_sequence", -1) == start + count - 1 && !value::flag(page, "retention_gap") &&
        value::flag(page, "has_more") == (start + count < total) &&
        inspect_records(json::member(page, "events"), start) == count;
}

fn inspect_run(app: const sdk::Agent&, id: i64, answer: const u8[:]) -> i64 {
    let key = app.sessions[id].control.run_id;
    let snapshot = sdk::run_snapshot(app, id, key);
    if snapshot.len == 0 || find(sdk::runs(app, id)[..], snapshot) < 0 { return -1; }
    var nodes: json::Node[>..] = [];
    var data: u8[>..] = [];
    let run, issue = json::parse(snapshot, nodes, data);
    if issue.len > 0 || value::text(run, "status") != "completed" || value::text(run, "id") != key[..] ||
       value::text(run, "session_id") != app.sessions[id].session[..] ||
       value::text(run, "result_text") != answer || sdk::active_tools(app, id)[..] != "[]" ||
       sdk::pending_confirmations(app, id)[..] != "[]" { return -2; }
    let total = value::number(run, "event_count");
    let all = sdk::run_events(app, id, key);
    var table: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let records, err = json::parse(all, table, bytes);
    if err.len > 0 || total <= 0 || inspect_records(records, 0) != total { return -3; }
    let binding = sdk::package_binding(app, id);
    if binding.len > 0 {
        if packages::binding(json::member(run, "package_binding"))[..] != binding[..] { return -5; }
        var matches = 0;
        guard records else { return -5; }
        json::each(records) { row =>
            let event = json::member(row, "event");
            if value::number(event, "kind") == agent::PACKAGE_BOUND {
                if value::text(event, "data") != binding[..] { return -5; }
                matches++;
            }
        }
        if matches != 1 { return -5; }
    }
    if !inspect_page(sdk::run_event_page(app, id, key, -1, 1), 0, 1, total) ||
       !inspect_page(sdk::run_event_page(app, id, key, 0, total), 1, total-1, total) { return -4; }
    return total;
}

const CONTROL_ID = "sdk-checkpoint";

struct Control {
    active: bool = false,
    stale: bool = false,
    targeted: bool = false,
    accepted: bool = false,
    repeated: bool = false,
    applied: bool = false,
    confirmed: bool = false,
    idle: bool = false,
    pending: bool = false,
    tool_active: bool = false,
    executing: bool = false,
    permission_seen: bool = false,
    write_seen: bool = false,
    exact_path: bool = false,
    exact_content: bool = false,
    epoch: i64 = -1,
}

fn pending_write(raw: const u8[:], control: Control&) -> bool {
    var table: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let root, err = json::parse(raw, table, bytes);
    let call = json::member(json::member(root, "params"), "toolCall");
    let input = json::member(call, "rawInput");
    control.permission_seen = err.len == 0 && value::text(root, "method") == "session/request_permission";
    control.write_seen = value::text(call, "title") == "write";
    control.exact_path = value::text(input, "file_path") == "held.txt";
    control.exact_content = value::text(input, "content") == "test";
    return control.permission_seen && control.write_seen && control.exact_path && control.exact_content;
}

fn submit_control(app: sdk::Agent&, id: i64, state: Control&, stop: bool, correction: const u8[:]) {
    let now, active = sdk::run_control_snapshot(app, id);
    if !active { return; }
    let epoch = now.epoch;
    state.pending = find(sdk::pending_confirmations(app, id)[..], "\"tool_name\":\"write\"") >= 0;
    state.tool_active = find(sdk::active_tools(app, id)[..], "\"name\":\"write\"") >= 0;
    state.epoch = epoch;
    state.active = now.active && now.session_id[..] == app.sessions[id].session[..] &&
        now.queued_controls == 0 && !now.interrupt_requested;
    state.stale = !sdk::steer(app, id, epoch, "bad-revision", "Invalid control", "", now.turn_revision+1);
    state.targeted = !sdk::steer(app, id, epoch, "bad-run", "Foreign control", "missing-run");
    if stop {
        state.accepted = sdk::interrupt(app, id, epoch, CONTROL_ID, correction, now.run_id, now.turn_revision);
    } else {
        state.accepted = sdk::steer(app, id, epoch, CONTROL_ID, correction, now.run_id, now.turn_revision);
        state.repeated = sdk::steer(app, id, epoch, CONTROL_ID, correction, now.run_id, now.turn_revision) &&
            !sdk::steer(app, id, epoch, CONTROL_ID, str(correction, "!"), now.run_id, now.turn_revision);
    }
    let ack, ok = sdk::control_receipt(app, id, epoch, CONTROL_ID);
    state.accepted = state.accepted && ok && ack.state == runctl::ACCEPTED && ack.accepted_at_ms > 0 &&
        ack.session_id[..] == now.session_id[..] && ack.run_id[..] == now.run_id[..] &&
        ack.sequence == now.last_sequence + 1 && ack.interrupt == stop;
}

fn finish_control(app: const sdk::Agent&, id: i64, state: Control&) {
    let _, active = sdk::run_control_snapshot(app, id);
    state.idle = !active;
    let ack, ok = sdk::control_receipt(app, id, state.epoch, CONTROL_ID);
    state.applied = ok && ack.state == runctl::APPLIED && ack.applied_at_ms >= ack.accepted_at_ms;
}

fn interrupt_turn(app: sdk::Agent&, id: i64, state: Control&, prompt: const u8[:]) {
    if !sdk::send(app, id, prompt) { exit(60); }
    while app.sessions[id].active {
        let event, ready = sdk::stream(app);
        if !ready { continue; }
        if event.kind == agent::REQUEST {
            if !state.accepted && pending_write(event.data, state) { submit_control(app, id, state, true, "stop on approval"); }
            if !state.accepted { sdk::confirm_tool_use(app, id, event.key, false); }
        }
        if event.kind == agent::ERROR { exit(61); }
    }
    finish_control(app, id, state);
    if !sdk::settle_memory(app) { exit(62); }
}

fn install_extension(app: sdk::Agent&, id: i64, action: const u8[:]) -> bool {
    var text: u8[>..] = [];
    if action == "mcp" {
        return read_file("../mcp.json", text) && sdk::add_mcp(app, id, text) == 1 &&
            sdk::mcps(app, id)[..] == """[{"name":"lab","tools":1}]""" && sdk::offered(app, id, "mcp__lab__sample");
    }
    if action == "skill" {
        return read_file("../inline.md", text) && sdk::add_skill(app, id, text) &&
            find(sdk::skill_names(app, id)[..], "\"parcel-lookup\"") >= 0;
    }
    return false;
}

fn withdraw_extension(app: sdk::Agent&, id: i64, action: const u8[:]) -> bool {
    if action == "mcp" {
        return sdk::remove_mcp(app, id, "lab") && sdk::mcps(app, id)[..] == "[]" &&
            !sdk::offered(app, id, "mcp__lab__sample");
    }
    if action == "skill" {
        return sdk::remove_skill(app, id, "parcel-lookup") &&
            find(sdk::skill_names(app, id)[..], "\"parcel-lookup\"") < 0;
    }
    return false;
}

fn extension_permission(action: const u8[:], raw: const u8[:]) -> bool {
    if action != "skill" && action != "mcp" && action != "runtime" { return false; }
    var table: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let root, err = json::parse(raw, table, bytes);
    let call = json::member(json::member(root, "params"), "toolCall");
    let input = json::member(call, "rawInput");
    if err.len > 0 || value::text(root, "method") != "session/request_permission" { return false; }
    if action == "runtime" {
        return value::text(call, "title") == dispatch::CONVERT && value::encode(input)[..] == dispatch::CONVERT_ARGS;
    }
    if action == "mcp" { return value::text(call, "title") == "mcp__lab__sample" && value::encode(input)[..] == "{}"; }
    return value::text(call, "title") == "Skill" && value::text(input, "skill_name") == "parcel-lookup";
}

fn verify_fixture(app: sdk::Agent&, id: i64, saved: u8[>..]&) -> bool {
    let presets = sdk::verification_presets(app, id);
    var discovered: u8[>..] = [];
    for preset in presets {
        for item in preset.commands { format(discovered, item.id, "=", item.command, "\n"); }
    }
    var expected: u8[>..] = [];
    if !read_file("../presets.txt", expected) || discovered[..] != expected[..] { return false; }
    var platform: u8[>..] = [];
    host_os(platform);
    let command = if platform[..] == "windows" { "type data\\parcel.txt > data\\result.txt" }
        else { "cat data/parcel.txt > data/result.txt" };
    var commands: sdk::VerificationCommand[>..] = [];
    commands.push(sdk::VerificationCommand { id: "copy", kind: "parcel", description: "copy synthetic fixture",
        command: command, required: true, timeout_ms: 5000, .. });
    commands.push(sdk::VerificationCommand { id: "nonzero", kind: "shell", description: "expected nonzero",
        command: "exit 7", expect_exit: 7, .. });
    var report: u8[>..] = [];
    if !sdk::verify_commands(app, id, "parcel", commands, report) ||
       !sdk::verification_reports(app, id, saved) || saved[..] != str("[", report[..], "]")[..] { return false; }
    var table: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let body, err = json::parse(report, table, buf);
    if err.len > 0 || value::text(body, "status") != "passed" || json::member(body, "effect_digest") { return false; }
    let checks = json::member(body, "checks");
    guard checks else { return false; }
    var count = 0;
    json::each(checks) { check =>
        let expected = if count == 0 { "true" } else { "false" };
        if value::text(check, "status") != "passed" ||
           value::encode(json::member(check, "required"))[..] != expected { return false; }
        count++;
    }
    return count == 2;
}

struct Ledger {
    budget_blocks: i64 = 0,
    hook_blocks: i64 = 0,
    reads: i64 = 0,
    checks: i64 = 0,
    records: i64 = 0,
    input: i64 = 0,
    output: i64 = 0,
}

thread_fn ledger_worker(inbox: channel::Channel<governance::Event>, sink: channel::Channel<Ledger>) {
    var counts = Ledger { .. };
    loop {
        let event, ready = governance::receive(inbox);
        if ready < 0 { break; }
        if ready == 0 { sleep_ms(1); continue; }
        var action = governance::ALLOW;
        if event.budget && event.tool == "bash" { action = governance::DENY; counts.budget_blocks++; }
        if !event.budget && event.tool == "write" { action = governance::DENY; counts.hook_blocks++; }
        if !event.budget && event.tool == "read" { counts.reads++; }
        if event.budget && event.phase == governance::GENERATE_START && event.estimated_prompt_tokens > 0 {
            counts.checks++;
        }
        if event.budget && event.phase == governance::GENERATE_END && event.success {
            counts.records++;
            counts.input += event.input;
            counts.output += event.output;
        }
        if !governance::respond(event, governance::Decision { action: action, .. }) { return; }
    }
    channel::try_send(sink, counts);
}

struct GuardHost {
    inbox: channel::Channel<governance::Event> = channel::Channel<governance::Event> { id: 0 },
    summary: channel::Channel<Ledger> = channel::Channel<Ledger> { id: 0 },
    thread: i64 = -1,
    ledger: Ledger = Ledger { .. },
}

fn install_guards(app: sdk::Agent&, id: i64, host: GuardHost&) -> bool {
    host.inbox = channel::open<governance::Event>(16, 1048576);
    host.summary = channel::open<Ledger>(1, 2048);
    host.thread = thread_spawn(ledger_worker, host.inbox, host.summary);
    let handler = governance::Handler { inbox: host.inbox, timeout_ms: 5000 };
    if !sdk::set_budget_guard(app, id, handler) ||
       !sdk::register_hook(app, id, governance::Hook { id: "parcel-guard", phase: governance::PRE_TOOL_USE, .. }) ||
       !sdk::register_hook_handler(app, id, "parcel-guard", handler) { return false; }
    var out: u8[>..] = [];
    let shell = sdk::tool(app, id, "bash", """{"command":"echo bad > shell.txt"}""", out);
    let write = sdk::tool(app, id, "write", """{"file_path":"blocked.txt","content":"bad"}""", out);
    return !shell && !write && sdk::hook_count(app, id) == 1 && sdk::budget_guard(app, id).inbox.id != 0;
}

fn remove_guards(app: sdk::Agent&, id: i64, host: GuardHost&) -> bool {
    let ok = sdk::unregister_hook_handler(app, id, "parcel-guard") && sdk::unregister_hook(app, id, "parcel-guard") &&
        sdk::set_budget_guard(app, id) && sdk::hook_count(app, id) == 0 && sdk::budget_guard(app, id).inbox.id == 0;
    channel::close(host.inbox);
    thread_wait(host.thread);
    let ledger, ready = channel::try_recv(host.summary);
    host.ledger = ledger;
    channel::release(host.inbox);
    channel::release(host.summary);
    return ok && ready == 1;
}

fn main() {
    if sdk::program_worker() { return; }
    var action: u8[>..] = [];
    arg(1, action);
    if action[..] == "inventory" {
        let all = sdk::sdk_capabilities();
        let baseline = sdk::sdk_baseline_capabilities();
        print("{\"schema\":\"", sdk::sdk_capabilities_schema(), "\",\"capabilities\":", sdk::serialized(all)[..],
              ",\"baseline\":", sdk::serialized(baseline)[..], "}");
        return;
    }
    var workspace: u8[>..] = [];
    var config: u8[>..] = [];
    if !cwd(workspace) || !env("ASTER_CONFIG", config) { exit(1); }
    var first: u8[>..] = [];
    var second: u8[>..] = [];
    if !read_file("../prompt.txt", first) || !read_file("../followup.txt", second) { exit(2); }
    var app = sdk::Agent { .. };
    if !sdk::create(app, workspace, config, "kimi-03/k3.2-flash") { exit(3); }
    let package_test = action[..] == "package";
    var ctx = packages::Context { .. };
    let reader = if package_test { dispatch::open_handbook(ctx) } else { -1 };
    let id = sdk::session(app, if dispatch::writing(action) { 2 } else { 0 }, ctx);
    let bound = package_test && sdk::package_binding(app, id)[..] == ctx.binding[..];
    var binding_event = false;
    if id < 0 { exit(4); }
    var task_host = dispatch::TaskHost { .. };
    let projected = action[..] == "runtime" && dispatch::project(app, id, task_host);
    let sid = app.sessions[id].session;
    let collision = sdk::resume_session(app, sid) < 0;
    var initial: u8[>..] = [];
    let count = inspect_history(app, id, initial);
    if count < 0 { exit(53); }
    let memory = action[..] == "memory";
    let visible = memory && memory_fixture(app, id, true);
    let lookup = if action[..] == "retrieval" { retrieval_fixture(app, id) } else { RetrievalEvidence { .. } };
    let steps = if action[..] == "direct" || action[..] == "direct_indexed" { direct_steps(app, id) } else { 0 };
    var evidence: u8[>..] = [];
    var host = GuardHost { .. };
    var routing = dispatch::Evidence { .. };
    var uri: u8[>..] = [];
    let probe = dispatch::workspace_probe(app, id, action, uri);
    dispatch::start(app, id, action, routing);
    let guarded = action[..] == "governance" && install_guards(app, id, host);
    let verified = action[..] == "verification" && verify_fixture(app, id, evidence);
    let installed = install_extension(app, id, action);
    let added = inspect_history(app, id, initial) - count;
    var answer: u8[>..] = [];
    var control = Control { .. };
    let steer = action[..] == "steer_deferred" || action[..] == "steer_allow";
    var correction: u8[>..] = [];
    if (steer || action[..] == "interrupt") && !read_file("../control.txt", correction) { exit(63); }
    if action[..] == "interrupt" { interrupt_turn(app, id, control, correction); }
    var schema_doc: u8[>..] = [];
    var structured: u8[>..] = [];
    if action[..] == "structured" && !read_file("../schema.json", schema_doc) { exit(81); }
    if action[..] == "attachment" {
        var parts: u8[>..] = [];
        if !read_file("../parts.json", parts) || !sdk::send_with_attachments(app, id, parts) { exit(80); }
    } else if !sdk::send(app, id, first, schema_doc) { exit(5); }
    while app.sessions[id].active {
        let event, ready = sdk::stream(app);
        if !ready { continue; }
        if event.kind == agent::TEXT { answer.append(event.data); }
        dispatch::observe(app, id, routing, event);
        if event.kind == agent::PACKAGE_BOUND { binding_event = event.data == ctx.binding[..]; }
        if event.kind == agent::EXECUTION_STARTED && event.data == "write" {
            control.executing = find(sdk::active_tools(app, id)[..], event.key) >= 0 &&
                sdk::pending_confirmations(app, id)[..] == "[]";
        }
        if event.kind == agent::REQUEST {
            let intended = steer && !control.accepted && pending_write(event.data, control);
            if intended { submit_control(app, id, control, false, correction); }
            let permitted = (intended && action[..] == "steer_allow") || extension_permission(action, event.data);
            control.confirmed = sdk::confirm_tool_use(app, id, event.key, permitted);
        }
        if event.kind == agent::ERROR || (event.kind == agent::FINISHED && event.key != "end_turn") { exit(6); }
        if event.kind == agent::FINISHED && schema_doc.len > 0 { sdk::structured_output(event, structured); }
    }
    if steer { finish_control(app, id, control); }
    let memory1 = wait_memory(app, id);
    let event_count = inspect_run(app, id, answer);
    dispatch::finish(app, id, action, routing);
    let removed = action[..] == "governance" && remove_guards(app, id, host);
    let withdrawn = withdraw_extension(app, id, action);
    if !sdk::save(app, id) { exit(7); }
    var stored: u8[>..] = [];
    let before = inspect_history(app, id, stored);
    let committed = if steer { control_count(app, id, correction) } else { 0 };
    let closed = sdk::close_session(app, id);
    let task_calls = dispatch::stop_task(task_host);
    let missing_provider = package_test && sdk::resume_session(app, sid) < 0;
    let resumed = sdk::resume_session(app, sid, 0, ctx);
    let rebound = package_test && sdk::current_package_binding(app, resumed)[..] == ctx.binding[..];
    if resumed < 0 { exit(8); }
    var recovered: u8[>..] = [];
    let restored = inspect_history(app, resumed, recovered);
    let replayed = if steer { control_count(app, resumed, correction) } else { 0 };
    if stored[..] != recovered[..] { exit(10); }
    let memory_restored = memory && memory_fixture(app, resumed, false);
    let artifact_restored = action[..] == "artifact" && dispatch::artifact(app, resumed, uri);
    var reports: u8[>..] = [];
    let verification_restored = evidence.len > 0 && sdk::verification_reports(app, resumed, reports) && reports[..] == evidence[..];
    var followup: u8[>..] = [];
    if !sdk::run(app, resumed, second, followup) { exit(9); }
    let memory2 = wait_memory(app, resumed);
    let after = inspect_history(app, resumed, recovered);
    if trim(recovered[..]) != trim(followup[..]) { exit(11); }
    var output: u8[>..] = [];
    format(output, "{\"model\":", value::quoted(app.model_id)[..], ",\"duplicate_rejected\":", collision,
        ",\"committed\":", committed, ",\"replayed\":", replayed,
        ",\"active\":", control.active, ",\"stale\":", control.stale, ",\"targeted\":", control.targeted,
        ",\"accepted\":", control.accepted, ",\"repeated\":", control.repeated,
        ",\"applied\":", control.applied, ",\"confirmed\":", control.confirmed, ",\"idle\":", control.idle,
        ",\"executing\":", control.executing, ",\"event_count\":", event_count, ",\"pending\":", control.pending, ",\"tool_active\":", control.tool_active,
        ",\"installed\":", installed, ",\"withdrawn\":", withdrawn, ",\"structured\":", value::quoted(structured)[..],
        ",\"direct_mask\":", steps, ",\"messages_added\":", added,
        ",\"verified\":", verified, ",\"verification_restored\":", verification_restored,
        ",\"guarded\":", guarded, ",\"removed\":", removed,
        ",\"budget_blocks\":", host.ledger.budget_blocks, ",\"hook_blocks\":", host.ledger.hook_blocks,
        ",\"hook_reads\":", host.ledger.reads, ",\"guard_checks\":", host.ledger.checks,
        ",\"guard_records\":", host.ledger.records, ",\"guard_input\":", host.ledger.input,
        ",\"guard_output\":", host.ledger.output);
    format(output, ",\"workspace_probe\":", probe, ",\"artifact_restored\":", artifact_restored);
    format(output, ",\"package_attached\":", bound, ",\"package_event\":", bound && event_count > 0,
        ",\"projected\":", projected, ",\"host_dispatches\":", task_calls,
        ",\"package_stream_event\":", binding_event,
        ",\"missing_provider\":", missing_provider, ",\"package_restored\":", rebound,
        ",\"permission_seen\":", control.permission_seen, ",\"write_seen\":", control.write_seen,
        ",\"exact_path\":", control.exact_path, ",\"exact_content\":", control.exact_content);
    let health = routing.middleware;
    format(output, ",\"meter_input\":", health.input_tokens, ",\"meter_output\":", health.output_tokens,
        ",\"meter_cached\":", health.cached_tokens, ",\"meter_written\":", health.cache_write_tokens,
        ",\"meter_reads\":", health.cache_read_reports, ",\"meter_writes\":", health.cache_write_reports);
    print(output[..],
        ",\"child_call_ok\":", routing.child_call_ok, ",\"child_finished\":", routing.child_finished,
        ",\"child_output\":", routing.child_output, ",\"child_success\":", routing.child_success,
        ",\"delegated\":", routing.delegated, ",\"child_count\":", routing.child_count,
        ",\"lane_ready\":", routing.ready, ",\"routed\":", routing.routed, ",\"hybrid_event\":", routing.hybrid,
        ",\"lane_idle\":", routing.healthy, ",\"pool_present\":", routing.pool_present,
        ",\"provider_calls\":", routing.provider_calls, ",\"usage_recorded\":", routing.recorded,
        ",\"memory_visible\":", visible, ",\"memory_restored\":", memory_restored,
        ",\"semantic_hit\":", lookup.semantic, ",\"hybrid_hit\":", lookup.hybrid,
        ",\"coverage_bps\":", lookup.coverage, ",\"vector_records\":", lookup.vectors,
        ",\"first\":", value::quoted(stored)[..], ",\"streamed\":", value::quoted(answer)[..],
        ",\"before\":", before, ",\"closed\":", closed, ",\"restored\":", restored,
        ",\"memory1\":", memory1, ",\"memory2\":", memory2,
        ",\"same_id\":", app.sessions[resumed].session[..] == sid[..], ",\"second\":", value::quoted(followup)[..],
        ",\"followup_tools\":", app.sessions[resumed].last.tools, ",\"after\":", after, "}");
    sdk::close(app);
    dispatch::close_handbook(ctx, reader);
    assert(app.closed);
}
