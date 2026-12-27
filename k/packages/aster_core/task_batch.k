// A fan-out owns one reply channel per branch and one cancellation token.
// Foreground branches settle before the parent releases either handle.
// Detached branches transfer ownership to the dispatcher at acknowledgement.
namespace agent;
import std;
import os;
import sync;
import channel;
import json;
import crypto;
import aster_schema;
import .turn;
import .policy;
import .catalog;
import .value;
import .generate_object;
import .worker_profiles;

struct Batch {
    size: i64 = 0,
    partial: bool = false,
    threshold: i64 = 0,
    deadline: i64 = 0,
    background: bool = false,
    forked: bool = false,
    hashes: u8[64][..32] = [],
}

fn branch_hash(task: json::Node?) -> u8[64] {
    let encoded = str("[", value::quoted(value::text(task, "agent"))[..], ",", value::quoted(value::text(task, "description"))[..],
        ",", value::quoted(value::text(task, "prompt"))[..], "]");
    var hash: u8[>..] = [];
    crypto::sha256_hex(encoded, hash);
    var key: u8[64] = [0; 64];
    for i in key.len { key[i] = hash[i]; }
    return key;
}

fn batch_number(node: json::Node?, key: const u8[:], omitted: i64) -> i64 {
    return if json::member(node, key) { value::number(node, key, -1) } else { omitted };
}

fn valid_batch(args: json::Node?, tasks: json::Node?, batch: Batch&,
               profiles: const workers::Spec[:] = [], direct: bool = false) -> bool {
    guard tasks else { return false; }
    if !value::is_array(tasks) { return false; }
    let _, partial_ok = json::as_bool(json::member(args, "allow_partial_failure"));
    if json::member(args, "allow_partial_failure") && !partial_ok { return false; }
    batch.partial = value::flag(args, "allow_partial_failure");
    batch.threshold = batch_number(args, "min_success_count", 0);
    let timeout = batch_number(args, "timeout_ms", 0);
    if json::member(args, "timeout_ms") {
        if timeout < 1 { return false; }
        batch.deadline = clock_ns() + min(timeout, 604800000) * 1000000;
    }
    if json::member(args, "min_success_count") && (batch.threshold < 1 || !batch.partial) { return false; }
    json::each(tasks) { task =>
        let role = value::text(task, "agent");
        let description = value::text(task, "description");
        let prompt = value::text(task, "prompt");
        let steps = batch_number(task, "max_steps", 8);
        if batch.size >= 32 || trim(description).len == 0 || description.len > 2048 || trim(prompt).len == 0 ||
            prompt.len > 262144 || steps < 1 || (!workers::builtin(role) &&
            workers::index(profiles, role, direct) < 0) { return false; }
        let rule = json::member(task, "output_schema");
        if rule {
            let document = value::encode(rule);
            if !object_tool::depth_ok(document) || !schema::supported(document) { return false; }
        }
        let detached, valid = json::as_bool(json::member(task, "background"));
        if json::member(task, "background") && !valid { return false; }
        let ctx_mode = value::text(task, "context_mode");
        if json::member(task, "context_mode") && ctx_mode != "isolated" && ctx_mode != "prefix_fork" { return false; }
        batch.forked = batch.forked || ctx_mode == "prefix_fork";
        batch.background = batch.background || detached;
        let hash = branch_hash(task);
        for previous in batch.hashes { if hash[..] == previous[..] { return false; } }
        batch.hashes.push(hash);
        batch.size++;
    }
    return batch.size >= 1 && batch.threshold <= batch.size &&
        (!batch.background || (batch.size == 1 && !batch.partial && batch.deadline == 0));
}

struct BranchReceipt {
    ok: bool,
    output: u8[],
    usage: Usage,
}

fn settle(mailbox: channel::ByteChannel, ok: bool, text: const u8[:], usage: Usage = Usage { .. }) {
    let receipt = BranchReceipt { ok: ok, output: text, usage: usage };
    let frame = to_bytes([copy(receipt)]);
    // One producer per mailbox, sized for a bounded result plus accounting.
    if channel::try_send(mailbox, frame) != 1 { channel::close(mailbox); }
}

struct Branch {
    reply: channel::ByteChannel,
    received: bool = false,
    offset: i64 = 0,
    length: i64 = 0,
}

fn consume(raw: const u8[:], totals: Usage&, data: u8[>..]&) -> bool {
    let replies, ok = from_bytes<BranchReceipt[>..]>(raw);
    if !ok || replies.len != 1 { data.append("Child result unavailable"); return false; }
    for item in replies {
        accumulate(totals, item.usage);
        data.append(item.output);
        return item.ok;
    }
    return false;
}

fn may_fork(name: const u8[:]) -> bool {
    return name == "task" || name == "program" || name == "batch";
}

fn inherited(task: json::Node?, source: const TaskPrefix&) -> TaskPrefix {
    if value::text(task, "context_mode") == "prefix_fork" {
        return TaskPrefix { messages: source.messages[..], digest: source.digest[..], scope: source.scope[..] };
    }
    return TaskPrefix { .. };
}

fn child_prompt(task: json::Node?, parent: const TaskPrefix&) -> u8[>..] {
    let prompt = value::text(task, "prompt");
    if parent.digest.len == 0 { return str(prompt); }
    let scope = if parent.scope.len == 0 { "root" } else { parent.scope[..] };
    return str("[Forked subtask from parent scope ", scope, "; parent prefix ", parent.digest, "]\n", prompt);
}

fn fanout(run: const Run&, args: json::Node?, totals: Usage&, result: u8[>..]&, call: const u8[:], source: const TaskPrefix&) -> bool {
    let list = if json::member(args, "tasks") { value::encode(json::member(args, "tasks")) } else { str("[", value::encode(args)[..], "]") };
    var nodes: json::Node[>..] = [];
    var fields: u8[>..] = [];
    let tasks, err = json::parse(list, nodes, fields);
    var batch = Batch { .. };
    if err.len > 0 || !valid_batch(args, tasks, batch, run.profiles, run.direct) {
        result.append("Provide 1–32 distinct tasks with agent, description and prompt. Background requires one task without fan-out options. min_success_count requires partial failure.");
        return false;
    }
    guard tasks else { return false; }
    json::each(tasks) { task =>
        if tools::listed(run.host.selection.workers, value::text(task, "agent")) {
            result.append("The requested agent is disabled for this session.");
            return false;
        }
    }
    if batch.forked && source.digest.len == 0 {
        result.append("Parent task context unavailable.");
        return false;
    }
    var group = sync::cancel_token_new();
    defer sync::cancel_token_release(group);
    var branches: Branch[..32] = [];
    json::each(tasks) { task =>
        let reply = channel::open_bytes(1);
        let descriptor = value::encode(task);
        let signature = batch.hashes[branches.len];
        branches.push(Branch { reply: reply, .. });
        post(Event { kind: TASK_START, owner: run.owner, token: if batch.background { sync::cancel_token_none() } else { group },
            key: call, data: descriptor[..], directory: run.instructions[..], metadata: signature[..],
            task_prefix: inherited(task, source), mailbox: reply, .. });
    }
    var received = 0;
    var succeeded = 0;
    var data: u8[>..] = [];
    var expired = false;
    while received < branches.len {
        if batch.deadline > 0 && clock_ns() >= batch.deadline { expired = true; }
        if expired || sync::cancel_token_is_canceled(run.cancel) || (batch.threshold > 0 && succeeded >= batch.threshold) {
            sync::cancel_token_cancel(group);
        }
        for i in branches.len {
            if branches[i].received { continue; }
            var raw: u8[>..] = [];
            let r = channel::try_recv(branches[i].reply, raw);
            if r == 0 { continue; }
            channel::release(branches[i].reply);
            let start = data.len;
            if consume(raw, totals, data) { succeeded++; }
            branches[i].offset = start;
            branches[i].length = data.len - start;
            branches[i].received = true;
            received++;
        }
        if received < branches.len { sleep_ms(4); }
    }
    if expired { result.append("Child task deadline reached.\n"); }
    for branch, i in branches {
        if i > 0 { result.push('\n'); }
        result.append(data[branch.offset..branch.offset + branch.length]);
    }
    return policy::child_batch_ok(branches.len, succeeded, batch.partial, batch.threshold, sync::cancel_token_is_canceled(run.cancel));
}

// Resolve a supplied name exactly once. Pin every later poll to the returned
// task ID, even if another child reuses the name before this wait expires.
fn query_child(run: const Run&, args: json::Node?, stop: bool, result: u8[>..]&) -> bool {
    let key = trim(value::text(args, "task_id"));
    let timeout = batch_number(args, "timeout_ms", 0);
    if key.len == 0 || key.len > 2048 || timeout < 0 || timeout > 300000 ||
        !value::fields(args, if stop { " task_id " } else { " task_id timeout_ms " }) {
        result.append("Invalid task ID or wait duration.");
        return false;
    }
    let expires = clock_ns() + timeout * 1000000;
    let mailbox = channel::open_bytes(1);
    defer channel::release(mailbox);
    var resolved: u8[..128] = "";
    var delay = 10;
    loop {
        if sync::cancel_token_is_canceled(run.cancel) { result.append("Task output wait cancelled"); return false; }
        let target = if resolved.len == 0 { key } else { resolved[..] };
        post(Event { kind: TASK_CONTROL, owner: run.owner, key: target,
            turns: if stop { 1 } else { 0 }, mailbox: mailbox, .. });
        var response: u8[>..] = [];
        while channel::try_recv(mailbox, response) == 0 { sleep_ms(1); }
        let uid, payload, found = split_once(response[..], '\n');
        if !found || uid.len == 0 || uid.len > resolved.cap { result.append("Malformed child result"); return false; }
        if uid == "!" { result.append(payload); return false; }
        let remaining = (expires - clock_ns()) / 1000000;
        if uid == "." || remaining <= 0 { result.append(payload); return true; }
        if resolved.len == 0 { resolved.append(uid); }
        sleep_ms(min(delay, remaining));
        delay = min(150, delay * 2);
    }
}
