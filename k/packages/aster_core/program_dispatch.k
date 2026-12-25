namespace agent;
import std;
import os;
import json;
import sync;
import aster_os;
import .turn;
import .config;
import .program;
import .agent;
import .executor;
import .stream;
import .images;
import .convergence;
import .computer;
import .effect_log;
import .background;
import .git_tool;
import .plugins;
import .generate_object;
import .stdio_rpc;
import .mcp;

// The worker can ask, never authorize. A script's allowed_tools is an
// additional ceiling on the turn's actual tool catalog and permission rules.
fn run_program(parent: const Run&, program: const model::Call&, raw: const u8[:], totals: Usage&, result: u8[>..]&,
    timeout_meta: u8[>..]&, declined: bool&, progress: convergence::Progress&, refused: i64&, active: jobs::Job[>..]&,
    trees: gitops::Tree[>..]&, log: effects::Journal&, screen: desktop::State&, details: u8[>..]&, source: const TaskPrefix&) -> bool {
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let args, issue = json::parse(raw, nodes, bytes);
    if issue.len > 0 || !value::is_object(args) || tools::denied(parent, "program", args) {
        refused = 1;
        result.append("Tool denied by the active policy");
        return false;
    }
    if parent.unreconciled {
        refused = 1;
        result.append("Tool denied by the active policy");
        return false;
    }
    // Dynamic execution requires its own approval even if every allowed
    // tool is read-only. Pin path-based code while the decision is pending.
    var task = programs::Script { .. };
    var error: u8[>..] = [];
    let ready = programs::prepare(parent, args, task, error);
    if !tools::authorize(parent, program, raw, args, result, timeout_meta, declined, totals.grants) {
        return false;
    }
    executing(parent, program);
    var external_status = -1;
    let handled, success = routed_tool(parent, program.name, raw, result, external_status);
    if handled { return success; }
    if !ready {
        if error.len == 0 { error.append("Invalid program arguments"); }
        result.append(error);
        return false;
    }
    var path: u8[>..] = [];
    if !product::executable(path) { result.append("Cannot locate program worker"); return false; }
    var run = copy(parent);
    run.cancel = sync::cancel_token_new();
    let timer = thread_spawn(object_tool::limit, parent.cancel, run.cancel, task.deadline);
    defer {
        sync::cancel_token_mark_done(run.cancel);
        thread_wait(timer);
        sync::cancel_token_release(run.cancel);
    }
    let argv = str(path[..], "\0--internal-program-worker\0\0");
    var worker = rpc::Peer { .. };
    if !rpc::open(worker, argv, run.workspace, run.cancel, task.deadline, false) {
        result.append("Unable to start program worker");
        return false;
    }
    defer rpc::close(worker);
    let request = str("{\"source\":", value::quoted(task.src)[..], ",\"inputs\":", task.inputs[..], "}");
    var count = 0;
    var blocked = false;
    var receipts: u8[>..] = [];
    let offered = tools::schemas(true, false, run.mode, run.remote, run.host);
    var sent = rpc::send(worker, request);
    while sent {
        var reply: u8[>..] = [];
        if !rpc::receive(worker, reply) || !rpc::live(worker) { break; }
        var items: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let frame, err = json::parse(reply, items, strings);
        if err.len > 0 || !value::is_object(frame) { break; }
        let kind = value::text(frame, "kind");
        if kind == "done" {
            if !programs::rendered(frame, count, receipts, task.budget, result) { return false; }
            let answer = value::encode(json::member(frame, "result"));
            if answer.len <= task.budget {
                format(details, "{\"script_result\":", answer[..], ",\"tool_call_count\":", count, "}");
            } else {
                format(details, "{\"script_result\":null,\"result_truncated\":true,\"tool_call_count\":", count, "}");
            }
            return true;
        }
        if kind == "error" {
            programs::bound(str("program script failed: ", value::text(frame, "error"), receipts[..]), task.budget, result);
            return false;
        }
        if kind != "tool" { break; }
        if blocked {
            refused = 1;
            programs::bound(str("No further tools after a refusal", receipts[..]), task.budget, result);
            return false;
        }
        let name = value::text(frame, "name");
        let input = json::member(frame, "args");
        let changes = tools::action(name) != 0 || plugin::tool(run.surfaces, name) >= 0 ||
            tools::elicitation(name) || name == "update_plan";
        let allowed = programs::permitted(task, name, input);
        if !policy::script_call(allowed, mcp::offered(offered, name), task.readonly, changes, count, task.calls, !rpc::live(worker)) {
            // This script has already been admitted. Rejecting a call against
            // the script's own allowlist is a script failure. The child never
            // reaches the host permission prompt.
            if !allowed {
                format(result, "tool '", if name.len <= 128 && config::clean(name) { name } else { "invalid" }, "' is not allowed for this PTC script");
            } else if count >= task.calls { format(result, "PTC script exceeded maxToolCalls=", task.calls); }
            else { refused = 1; result.append("Tool not allowed for this program script"); }
            return false;
        }
        count++;
        var call = model::Call { .. };
        call.name.append(name);
        format(call.id, "call_", store::unique()[..]);
        let body = value::encode(input);
        var output: u8[>..] = [];
        var changeset: u8[>..] = [];
        var committed: u8[>..] = [];
        var photos = images::Batch { .. };
        var child_details: u8[>..] = [];
        var status = -1;
        var denied = 0;
        var child_declined = false;
        tool_open(run, call, body);
        let ok = execute_one(run, call, body, totals, output, timeout_meta, child_declined, progress, denied,
            active, trees, log, status, changeset, photos, committed, screen, child_details, source);
        tool_close(run, call, body, ok, status, output, changeset, timeout_meta);
        let code = if status >= 0 { status } else if ok { 0 } else { 1 };
        let response = programs::outcome(call.name, code, output, task.budget, receipts, count);
        // The script may inspect the child's nonzero exitCode and render a
        // failure summary. A declined operation must never be retried.
        blocked = child_declined || denied > 0 || output[..] == "Tool denied by the active policy";
        sent = rpc::send(worker, response);
    }
    let why = if sync::cancel_token_is_canceled(parent.cancel) { "program script cancelled" }
        else if !rpc::live(worker) { "program script timed out" } else { "program worker failed" };
    programs::bound(str(why, receipts[..]), task.budget, result);
    return false;
}
