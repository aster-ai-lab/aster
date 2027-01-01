namespace agent;
import std;
import os;
import json;
import channel;
import sync;
import .turn;
import .governance;
import .lanes;
import .batch;
import .agent;
import .executor;
import .boundary;
import .stream;
import .images;
import .convergence;
import .computer;
import .effect_log;
import .background;
import .git_tool;
import .plugins;
import .verification;

struct Reader {
    index: i64,
    call: model::Call,
    mailbox: channel::ByteChannel,
    thread: i64,
}

fn safe_parallel(run: const Run&, tool: const u8[:]) -> bool {
    if plugin::tool(run.surfaces, tool) >= 0 { return false; }
    return (tool == "read" && !run.client_read) || tool == "ls" || tool == "search" || tool == "output_check";
}

thread_fn batch_reader(run: Run, name: u8[], input: u8[], mailbox: channel::ByteChannel) {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let args, issue = json::parse(input, nodes, decoded);
    var output: u8[>..] = [];
    var pictures = images::Batch { .. };
    var details: u8[>..] = [];
    var ok = false;
    if issue.len > 0 || !value::is_object(args) || !safe_parallel(run, name) || tools::denied(run, name, args) ||
        policy::access(run.mode, tools::action(name), false, false) != 1 {
        output.append("Tool denied by the active policy");
    } else if boundary::check(run, name, args, false, output) {
        ok = tools::invoke(run, name, args, output, run.directory, pictures, details);
    }
    output.push(if ok { 1 } else { 0 });
    if channel::try_send(mailbox, output) != 1 { channel::close(mailbox); }
}

fn receive_step(run: const Run&, plan: batches::Plan&, readers: Reader[>..]&, log: effects::Journal&, totals: Usage&) {
    for reader in readers {
        thread_wait(reader.thread);
        var result: u8[>..] = [];
        let delivered = channel::try_recv(reader.mailbox, result);
        channel::release(reader.mailbox);
        if delivered != 1 || result.len == 0 {
            batches::complete(plan, reader.index, false, 1, "Missing or oversized tool result");
        } else {
            let success = result[result.len - 1] == 1;
            batches::complete(plan, reader.index, success, -1, result[..result.len - 1]);
        }
        let entry = plan.entries[reader.index];
        let raw_args = batches::get(plan.arguments, entry.args);
        let raw_out = batches::get(plan.output, entry.result);
        if entry.success && run.continuation && entry.name[..] == "read" && log.checked_read.len == 0 {
            if verification::read_report(run, log, raw_args, raw_out).len > 0 { totals.checks++; }
        }
        var diff: u8[>..] = [];
        tool_close(run, reader.call, raw_args, entry.success, entry.exit_code,
            raw_out, diff, "");
    }
    readers.clear();
}

fn parallel_step(run: const Run&, plan: batches::Plan&, step: i64, log: effects::Journal&, totals: Usage&) {
    var readers: Reader[>..] = [];
    for item, index in plan.entries {
        if item.step != step || item.finished { continue; }
        if sync::cancel_token_is_canceled(run.cancel) { break; }
        let box = channel::open_bytes(1, 8388609);
        let raw = batches::get(plan.arguments, item.args);
        var call = model::Call { name: item.name, .. };
        format(call.id, "call_", store::unique()[..]);
        tool_open(run, call, raw);
        executing(run, call);
        let thread = thread_spawn(batch_reader, copy(run), item.name[..], raw, box);
        readers.push(Reader { index: index, call: call, mailbox: box, thread: thread });
        if readers.len == plan.concurrency { receive_step(run, plan, readers, log, totals); }
    }
    receive_step(run, plan, readers, log, totals);
}

fn run_batch(run: const Run&, batch: const model::Call&, raw: const u8[:], totals: Usage&, result: u8[>..]&,
    timeout_meta: u8[>..]&, declined: bool&, progress: convergence::Progress&, refused: i64&, active: jobs::Job[>..]&,
    trees: gitops::Tree[>..]&, log: effects::Journal&, screen: desktop::State&, source: const TaskPrefix&) -> bool {
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let args, issue = json::parse(raw, nodes, bytes);
    var plan = batches::Plan { .. };
    if issue.len > 0 || !batches::prepare(args, plan) {
        result.append("Invalid batch. Provide 1–32 non-nested invocations with unique IDs, object args and steps from 1 to 32.");
        return false;
    }
    var read_only = true;
    for item in plan.entries {
        if tools::action(item.name) != 0 || plugin::tool(run.surfaces, item.name) >= 0 || tools::elicitation(item.name) ||
            item.name[..] == "update_plan" { read_only = false; }
    }
    if (!read_only && run.unreconciled) || tools::denied(run, "batch", args) ||
        (read_only && policy::access(run.mode, 0, false, false) != 1) {
        refused = 1;
        result.append("Tool denied by the active policy");
        return false;
    }
    if !read_only && !tools::authorize(run, batch, raw, args, result, timeout_meta, declined, totals) { return false; }
    executing(run, batch);
    var status = -1;
    let handled, success = routed_tool(run, batch.name, raw, result, status);
    if handled { return success; }
    for step in 1..plan.highest + 1 {
        if sync::cancel_token_is_canceled(run.cancel) { result.append("Batch cancelled"); return false; }
        let size = batches::resolve_step(plan, step);
        if size < 0 { result.append("Cannot resolve prior tool results"); return false; }
        if size == 0 { continue; }
        var parallel = !governance::enabled(run.governance) && !lanes::overrides_tools(run.lanes);
        for item in plan.entries {
            if item.step == step && !item.finished && !safe_parallel(run, item.name) { parallel = false; }
        }
        if policy::parallel_batch(parallel, size, plan.concurrency, sync::cancel_token_is_canceled(run.cancel)) {
            parallel_step(run, plan, step, log, totals);
        } else {
            for i in plan.entries.len {
                let item = plan.entries[i];
                if item.step != step || item.finished { continue; }
                if sync::cancel_token_is_canceled(run.cancel) { result.append("Batch cancelled"); return false; }
                var call = model::Call { name: item.name, .. };
                format(call.id, "call_", store::unique()[..]);
                let input = batches::get(plan.arguments, item.args);
                var response: u8[>..] = [];
                var changes: u8[>..] = [];
                var committed: u8[>..] = [];
                var photos = images::Batch { .. };
                var details: u8[>..] = [];
                var status = -1;
                var denied = 0;
                tool_open(run, call, input);
                let ok = execute_one(run, call, input, totals, response, timeout_meta, declined, progress, denied,
                    active, trees, log, status, changes, photos, committed, screen, details, source);
                if ok && run.continuation && item.name[..] == "read" && log.checked_read.len == 0 {
                    if verification::read_report(run, log, input, response).len > 0 { totals.checks++; }
                }
                tool_close(run, call, input, ok, status, response, changes, timeout_meta);
                batches::complete(plan, i, ok, status, response);
                if declined || denied > 0 {
                    refused = denied;
                    batches::render(plan, result);
                    return false;
                }
            }
        }
        batches::bind_step(plan, step);
    }
    return batches::render(plan, result) && !sync::cancel_token_is_canceled(run.cancel);
}
