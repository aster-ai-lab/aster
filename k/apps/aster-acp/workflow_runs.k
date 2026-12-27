// Hosts only the validated sequence of read-only steps. Never invoke an
// external interpreter, or feed a generated answer back into the parser.
import std;
import json;
import os;
import path;
import text.unicode;
import aster_core;
import aster_core.workflow;
import aster_skills;
import .protocol;
import .resource_list;
import .resources;
import .saved_workflows;
import .isolated;

fn run_index(server: const Server&, owner: i64, name: const u8[:]) -> i64 {
    for run, i in server.workflows {
        if run.owner == owner && run.handle[..] == name { return i; }
    }
    return -1;
}

fn workflow_summary(run: const workflow::Run&) -> u8[>..] {
    var text = str(workflow::state(run.status), "  ", if run.phase.len > 0 { run.phase[..] } else { "Tasks" },
        "  ", run.calls, "/", run.count, " agents  budget ", run.budget);
    if run.child.len > 0 { format(text, "  explore ", run.child[..]); }
    else if run.last.end > run.last.start {
        format(text, "  ", unicode::truncate_utf8(run.data[run.last.start..run.last.end], 640));
    }
    return text;
}

fn workflow_overview(server: const Server&, owner: i64) -> u8[>..] {
    var out: u8[>..] = [];
    for run in server.workflows {
        if run.owner == owner { format(out, run.handle[..], "  ", workflow_summary(run)[..], "\n"); }
    }
    if out.len == 0 { out.append("No workflow runs in this session.\n"); }
    out.append("/workflow <name> [--agent-budget N] [--effort level] [JSON]\n");
    out.append("Manage a run with pause, resume, stop or save followed by its name.");
    return out;
}

fn workflow_notice(server: const Server&, index: i64, detail: const u8[:]) {
    let run: const workflow::Run& = server.workflows[index];
    update(server.sessions[run.owner], str("{\"sessionUpdate\":\"workflow_result\",\"id\":",
        value::quoted(run.handle)[..], ",\"status\":", value::quoted(workflow::state(run.status))[..],
        ",\"text\":", value::quoted(unicode::truncate_utf8(detail, 32768))[..], "}"), "", true, false, true);
}

fn advance_workflow(server: Server&, cat: const config::Catalog&, index: i64) {
    while server.workflows[index].status == .Running && server.workflows[index].child.len == 0 {
        let run: workflow::Run& = server.workflows[index];
        if run.next == run.steps.len {
            run.status = .Completed;
            workflow_notice(server, index, str(run.data[run.last.start..run.last.end]));
            return;
        }
        let kind = run.steps[run.next].kind;
        if kind == .Agent && run.calls >= run.budget {
            run.status = .Limited;
            workflow_notice(server, index, "Agent budget reached. Bare resume cannot increase the budget.");
            return;
        }
        var text: u8[>..] = [];
        if !workflow::expression(run, text) { break; }
        if kind == .Agent {
            if trim(text[..]).len == 0 { break; }
            let owner = run.owner;
            let model = run.model;
            let effort = run.effort;
            let label = str("workflow ", run.handle[..], " step ", run.calls + 1);
            var child: u8[..128] = "";
            if !isolated_task(server, cat, owner, model, effort, label, text, child) { break; }
            server.workflows[index].child = child;
            server.workflows[index].calls++;
            return;
        }
        if kind == .Phase {
            if text.len > run.phase.cap || !resource_key(text) { break; }
            run.phase.clear();
            run.phase.append(text[..]);
        }
        if !workflow::commit(run, text) { break; }
        if kind == .Pause {
            run.status = .Paused;
            workflow_notice(server, index, text);
            return;
        }
    }
    if server.workflows[index].status == .Running && server.workflows[index].child.len == 0 {
        server.workflows[index].status = .Failed;
        workflow_notice(server, index, "Could not execute this workflow step.");
    }
}

fn workflow_finished(server: Server&, cat: const config::Catalog&, event: const agent::Event&) {
    for i in server.workflows.len {
        let run: workflow::Run& = server.workflows[i];
        if run.owner != event.owner || run.child.len == 0 || run.child[..] != event.key { continue; }
        defer publish_workflows(server, event.owner);
        run.child.clear();
        if run.status == .Stopped { return; }
        if event.turns != 1 || !workflow::commit(run, event.metadata) {
            run.status = .Failed;
            workflow_notice(server, i, "The isolated agent did not complete or the result exceeded the workflow limit.");
            return;
        }
        if run.status == .Running { advance_workflow(server, cat, i); }
        return;
    }
}

fn save_workflow(run: const workflow::Run&) -> u8[>..] {
    if run.handle[..] != run.name[..] || run.skill {
        return str("Only an original, named script can be saved. Choose a new meta.name for a copy.");
    }
    let home = store::product_home();
    let directory = config::join_path(home, "workflows");
    if !path::is_abs(home) || !store::private_dir(home) || !store::private_dir(directory) {
        return str("Cannot open the user workflows directory.");
    }
    let file = config::join_path(directory, str(run.name[..], ".rhai"));
    if store::publish_new(file, run.data[..run.size]) { return str("Saved user workflow ", run.name[..], "."); }
    var old: u8[>..] = [];
    if store::read_bounded(file, 65536, old) && old[..] == run.data[..run.size] { return str("Workflow already saved."); }
    return str("Cannot save workflow. Existing files were left unchanged.");
}

fn manage_workflow(server: Server&, cat: const config::Catalog&, owner: i64, action: const u8[:], name: const u8[:]) -> u8[>..] {
    if name.len == 0 { return str("Choose a run by name.\n", workflow_overview(server, owner)[..]); }
    let index = run_index(server, owner, name);
    if index < 0 { return str("No such workflow run in this session."); }
    let run: workflow::Run& = server.workflows[index];
    if action == "save" { return save_workflow(run); }
    if action == "resume" && run.status == .Limited { return str("Bare resume cannot increase the agent budget."); }
    if action == "resume" && run.status == .Paused {
        run.status = .Running;
        advance_workflow(server, cat, index);
        return str("Resumed ", name, ".");
    }
    if action == "pause" && run.status == .Running {
        run.status = .Paused;
        return str("Paused ", name, ". Any in-flight read-only step will finish before the pause.");
    }
    if action == "stop" && (run.status == .Running || run.status == .Paused || run.status == .Limited) {
        run.status = .Stopped;
        if run.child.len > 0 { taskhost::cancel_task(server.sessions[owner].family, false, run.child); }
        return str("Stopped ", name, ".");
    }
    return str("Cannot ", action, " a run that is ", workflow::state(run.status), ".");
}

fn workflow_source(server: const Server&, cat: const config::Catalog&, owner: i64, name: const u8[:],
                   raw: u8[>..]&) -> i64, bool {
    if !plugin::unchanged(server.plugins) || (server.plugins.handle != 0 &&
       !plugin::workspace_ok(server.plugins, server.sessions[owner].workspace)) { return -1, false; }
    let env_run = resource_run(server, cat, owner);
    var rows = ResourceList { .. };
    var seen = str("\n", skills::SELF_AWARENESS, "\n");
    let begin = saved_workflows(env_run, rows, seen, name, raw);
    if begin >= 0 || rows.truncated { return begin, false; }
    if permissions::restricted(env_run.denies, "skill") { return -1, false; }
    let query = str("{\"skill_name\":", value::quoted(name)[..], "}");
    var nodes: json::Node[>..] = [];
    var values: u8[>..] = [];
    let request, err = json::parse(query, nodes, values);
    var doc = skill::Document { .. };
    var message: u8[>..] = [];
    if err.len > 0 || !skills::load(env_run, request, doc, message) || doc.disabled { return -1, false; }
    format(raw, "agent(", value::quoted(str(message[..], "\nWorkflow arguments\n"))[..], " + args);");
    return 0, true;
}

fn workflow_request(server: Server&, cat: const config::Catalog&, owner: i64, arg: const u8[:]) -> u8[>..] {
    let name, tail = commands::parts(arg);
    if arg.len == 0 || arg == "runs" { return workflow_overview(server, owner); }
    if name == "pause" || name == "stop" || name == "resume" || name == "save" {
        return manage_workflow(server, cat, owner, name, tail);
    }
    var enabled: u8[>..] = [];
    if env("GROK_WORKFLOWS", enabled) && enabled[..] == "0" { return str("Workflows are disabled."); }
    if !plugin::segment(name) || name.len > 128 || name == "runs" || tail.len > 4096 ||
       permissions::restricted(server.sessions[owner].denies, "task") { return str("Invalid or unavailable workflow."); }
    var total = 0;
    for item in server.workflows { if item.owner == owner { total++; } }
    if total >= 64 { return str("The session retains up to 64 workflow runs."); }
    let split_at = find(tail, "{");
    let flags = if split_at >= 0 { trim(tail[..split_at]) } else { tail };
    let data = if split_at >= 0 { tail[split_at..] } else { "{}" };
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let args, issue = json::parse(data, nodes, strings);
    let selected = server.sessions[owner].model;
    var run = workflow::Run { owner: owner, model: selected, effort: server.sessions[owner].effort, .. };
    if issue.len > 0 || !value::is_object(args) || !workflow::options(run, args, flags, cat.models[selected].control) {
        return str("Expected workflow flags followed by a JSON object. Check the agent budget and effort.");
    }
    var raw: u8[>..] = [];
    let begin, skill = workflow_source(server, cat, owner, name, raw);
    if begin < 0 { return str("No enabled workflow with that name."); }
    if !workflow::program(run, raw, begin, args) {
        return str("Unsupported workflow or missing argument. No steps were started.");
    }
    run.skill = skill;
    run.name.append(name);
    var handle = str(name);
    var suffix = 1;
    while run_index(server, owner, handle) >= 0 {
        suffix++;
        handle = str(name, "-", suffix);
    }
    run.handle.append(handle[..]);
    let index = server.workflows.len;
    server.workflows.push(run);
    advance_workflow(server, cat, index);
    return str("Workflow ", handle[..], "  ", workflow_summary(server.workflows[index])[..]);
}

fn publish_workflows(server: const Server&, owner: i64) {
    let s: const Session& = server.sessions[owner];
    if !s.session_workflows { return; }
    var rows: u8[>..] = [];
    for run in server.workflows {
        if run.owner != owner { continue; }
        if rows.len > 0 { rows.push(','); }
        let summary = workflow_summary(run);
        var single: u8[>..] = [];
        each_utf8(summary) { cp =>
            if cp < 32 || (cp >= 127 && cp <= 159) { single.push(' '); }
            else { unicode::encode_rune(cp as u32, single); }
        }
        format(rows, "{\"handle\":", value::quoted(run.handle)[..], ",\"summary\":",
            value::quoted(unicode::truncate_utf8(single, 1024))[..],
            ",\"canSave\":", !run.skill && run.name[..] == run.handle[..], "}");
    }
    update(s, str("{\"sessionUpdate\":\"workflow_state\",\"runs\":[", rows[..], "]}"), "", true, false, true);
}
