namespace agent;
import std;
import os;
import json;
import sync;
import channel;
import .turn;
import .governance;
import .skills;
import .generate_object;
import .pre_analysis;
import aster_skills;
import aster_schema;
import .permission_rules;
import .worker_access;
import aster_packages;
import .output;
import .transport;
import .config;
import .followup;
import .executor;
import .host_search;
import .wiki;
import aster_web.circuit;
import aster_web.result_html;
import .artifact_view;
import .goal;
import .question;
import .effect_run;
import .scope_tree;
import .convergence;
import .compaction;
import .background;
import .admission;
import .delegation;
import .task_batch;
import .batch;
import .batch_dispatch;
import .program_dispatch;
import .patch_plan;
import .download_tool;
import .images;
import .computer;
import .retention;
import .standing;
import .snapshot;
import .prefix;
import .verification;
import .catalog;
import .boundary;
import .git_tool;
import .render;

fn question_context(raw: const u8[:]) -> u8[>..] {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let args, err = json::parse(raw, nodes, decoded);
    if err.len > 0 { return str("{}"); }
    return str("{\"question\":", value::quoted(value::text(args, "question"))[..], "}");
}

// Chat Completions replays a complete call/result pair. Keep both sides
// aligned with the journal, including when the provider reuses an ID.
fn align_chat_ids(run: const Run&, reply: model::Completion&, calls: const model::Call[:]) {
    if calls.len == 0 || config::protocol_of(config::connection(run.provider, run.model)) != "openai" { return; }
    for call, i in calls { reply.calls[i].id = call.id; }
}

fn add_assistant(history: u8[>..]&, reply: const model::Completion&) {
    history.append(",{\"role\":\"assistant\",\"content\":");
    if reply.text.len == 0 && reply.calls.len > 0 { history.append("null"); }
    else { json::format_string(history, reply.text); }
    if reply.calls.len > 0 {
        history.append(",\"tool_calls\":[");
        for call, i in reply.calls {
            if i > 0 { history.push(','); }
            let raw = model::arguments(reply, i);
            // The transcript keeps the question in the durable call. The next
            // inference receives the selected answer without competing options.
            let visible = if call.name[..] == "ask_user" && reply.gemini_parts.len == 0 { question_context(raw) } else { str(raw) };
            format(history, "{\"type\":\"function\",\"id\":", value::quoted(call.id)[..], ",\"function\":{\"name\":", value::quoted(call.name)[..], ",\"arguments\":", value::quoted(visible)[..], "}}");
        }
        history.push(']');
    }
    model::gemini_state(history, reply);
    history.push('}');
}

fn add_result(history: u8[>..]&, call: const model::Call&, result: const u8[:], code: i64 = -1) {
    // A free-text answer is consumed as raw JSON. Forms follow the tool result contract.
    let observed = if code >= 0 && !(code == 0 && call.name[..] == "ask_user") { str("Tool exit code: ", code, "\n", result) } else { str(result) };
    format(history, ",{\"role\":\"tool\",\"tool_call_id\":", value::quoted(call.id)[..], ",\"content\":", value::quoted(observed)[..], "}");
}

fn check_read(run: const Run&, progress: convergence::Progress&, args: json::Node?, raw: const u8[:], result: u8[>..]&, refusal: i64&) -> i64 {
    let index = convergence::read_key(run, args, raw, progress);
    if index < 0 { return -1; }
    let item = progress.reads[index];
    refusal = policy::repeated_observation(item.uses, item.refusals);
    if refusal > 0 {
        progress.reads[index].refusals++;
        result.append("The host refused a repeated read of unchanged content. Use the earlier observation or investigate a different source.");
    }
    return index;
}

const REFUSAL_CYCLE = "run.tool_refusal_cycle: repeated requests after a host refusal made no new progress. Supply the required host input or use a different authorized source.";

fn investigate(run: const Run&, token: sync::CancelToken, child: children::Tracker&, prompt: const u8[:], verify: bool, totals: Usage&, output: u8[>..]&, scoped: bool = false, rules: const u8[:] = "", steps: i64 = 8, forward: bool = false, files: bool = false, prefix: const u8[:] = "") -> bool {
    let folder = child.directory[..];
    let id = child.session[..];
    var journal = effects::Journal { .. };
    let issue = effects::open(journal, folder, id);
    defer effects::close(journal);
    if issue.len > 0 || !effects::begin(journal, prompt) { return false; }
    var progress = convergence::Progress { .. };
    var history: u8[>..] = [];
    if prefix.len > 0 {
        format(history, prefix, ",{\"role\":\"user\",\"content\":", value::quoted(prompt)[..], "}");
    } else {
        format(history, "{\"role\":\"user\",\"content\":", value::quoted(prompt)[..], "}");
    }
    let mask = child_tools(scoped, rules, run.denies, files);
    let exhausted = mask == 0 && !(verify && run.mode == 3 && run.unattended);
    for _ in steps {
        if sync::cancel_token_is_canceled(run.cancel) || sync::cancel_token_is_canceled(token) { return false; }
        var reply = model::Completion { .. };
        if !model::infer(run, history, reply, totals, true, token, output, verify, "", exhausted, true, "", mask) { return false; }
        if !images::retire(history, run.workspace, run.directory) { return false; }
        child.turns++;
        child.tokens += reply.input + reply.output;
        children::announce(run, child);
        if reply.invalid_name { output.append("Invalid child tool name"); return false; }
        var calls: model::Call[>..] = [];
        if !effects::model_turn(journal, reply, calls) { return false; }
        align_chat_ids(run, reply, calls);
        if calls.len == 0 {
            add_assistant(history, reply);
            if files && !verification::worker_ready(run, journal) {
                output.append("Child changes require a current verification receipt.");
                return false;
            }
            if !effects::complete(journal) || !store::save(folder, id, str(run.provider.id[..], "/", run.model.id[..]), history) { return false; }
            output.append(reply.text[..]);
            return true;
        }
        add_assistant(history, reply);
        var pixels: u8[>..] = [];
        for call, i in calls {
            var photos = images::Batch { .. };
            var details: u8[>..] = [];
            if sync::cancel_token_is_canceled(token) { return false; }
            let payload = effects::call_args(reply, i);
            var nodes: json::Node[>..] = [];
            var decoded: u8[>..] = [];
            let args, err = json::parse(payload, nodes, decoded);
            var result: u8[>..] = [];
            let name = call.name[..];
            let shell = name == "bash" && verify && run.mode == 3 && run.unattended;
            let change = name == "write" || name == "edit" || name == "patch";
            let denied = err.len != 0 || !value::is_object(args) || (!shell && !worker_offered(mask, name)) ||
                (scoped && !worker_permitted(rules, name, run.workspace, args)) || tools::denied(run, name, args);
            let identity = effects::identity_json(journal, run, call, true);
            if !effects::prepare(journal, identity, call, payload, shell || change) { return false; }
            let client_id = value::quoted(str(child.task[..], "/", call.id[..]));
            if forward {
                let card = if err.len == 0 { tools::card(name, payload) } else { str("null") };
                let started = str("{\"sessionUpdate\":\"tool_call\",\"toolCallId\":", client_id[..],
                    ",\"title\":", value::quoted(tools::title(name))[..], ",\"kind\":\"", tools::kind(name),
                    "\",\"status\":\"in_progress\",\"rawInput\":", card[..], "}");
                post(Event { kind: CHILD_TOOL, owner: run.owner, key: child.task[..], data: started[..], .. });
            }
            var exit_status = -1;
            var refused = 0;
            var ok = false;
            var before = effects::Snapshot { entry_limit: run.observation_entries, .. };
            var after = effects::Snapshot { entry_limit: run.observation_entries, .. };
            var committed: u8[>..] = [];
            if denied { result.append("Tool unavailable to this child agent."); }
            else if !preflight(run, governance::PRE_TOOL_USE, name, payload, token, result) { refused = 1; }
            else if (shell || change) && !boundary::check(run, name, args, false, result) { refused = 1; }
            else if shell || change {
                effects::capture(before, run.workspace, run.cancel);
                var diff: u8[>..] = [];
                if shell { ok = tools::shell(run, args, result, exit_status, token); }
                else if name == "patch" { ok = tools::patch(run, args, result, diff, committed); }
                else { ok = tools::change(run, args, name == "edit", result, diff, committed); }
                effects::capture(after, run.workspace, if tools::settled_shell(name, exit_status) { sync::cancel_token_none() } else { run.cancel });
            } else {
                let r = if name == "read" { check_read(run, progress, args, payload, result, refused) } else { -1 };
                if refused == 0 { ok = tools::invoke(run, name, args, result, folder, photos, details); }
                convergence::update_read(progress, r, ok);
            }
            let observation = effects::delta(before, after, journal.changed);
            let prior_checks = totals.checks;
            if files && change {
                verification::observe(run, journal, name, payload, exit_status, ok, observation, committed, totals);
            }
            let report = if totals.checks > prior_checks { verification::checked_report(run, journal, name) } else { str("") };
            observed(run, governance::POST_TOOL_USE, name, result, token, ok);
            let cancelled = sync::cancel_token_is_canceled(token);
            if !effects::result(journal, identity, call, ok, denied || refused != 0, cancelled, result, observation, exit_status, payload, photos.references, report, details) { return false; }
            if forward {
                let finished = str("{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":", client_id[..],
                    ",\"status\":\"", if ok { "completed" } else { "failed" },
                    "\",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":", value::quoted(render::preview(name, result))[..],
                    "}}]", render::raw(name, payload, ok, exit_status, result)[..], "}");
                post(Event { kind: CHILD_TOOL, owner: run.owner, key: child.task[..], data: finished[..], .. });
            }
            children::record_tool(child, name, ok);
            children::announce(run, child);
            if refused == 2 { output.append(REFUSAL_CYCLE); return false; }
            add_result(history, reply.calls[i], result, effects::result_code(name, ok, denied || refused != 0, cancelled, exit_status));
            if photos.pixels.len > 0 {
                if pixels.len > 0 { pixels.push(','); }
                if pixels.len + photos.pixels.len > 55924160 { output.append("Image batch exceeds 40 MiB."); return false; }
                pixels.append(photos.pixels[..]);
            }
        }
        images::after_tools(history, pixels);
    }
    output.append("Child agent reached the model turn limit");
    return false;
}

// Parent cancellation can arrive through the wall-clock watchdog as
// well as the ACP dispatcher. Stopping just a child must not stop its parent.
thread_fn follow_parent(parent: sync::CancelToken, child: sync::CancelToken) {
    while !sync::cancel_token_wait_done(child, 20) {
        if sync::cancel_token_is_canceled(parent) {
            sync::cancel_token_cancel(child);
            return;
        }
        if sync::cancel_token_is_canceled(child) { return; }
    }
}

fn delegate(run: const Run&, args: json::Node?, totals: Usage&, result: u8[>..]&, source: const TaskPrefix&, call: const u8[:] = "", scoped: bool = false, rules: const u8[:] = "") -> bool {
    let form = if json::member(args, "tasks") { value::encode(json::member(args, "tasks")) } else { str("[", value::encode(args)[..], "]") };
    var messages: json::Node[>..] = [];
    var fields: u8[>..] = [];
    let tasks, issue = json::parse(form, messages, fields);
    if issue.len != 0 { return false; }
    guard tasks else { result.append("Missing tasks"); return false; }
    if !value::is_array(tasks) { result.append("Expected an array of tasks"); return false; }
    var n = 0;
    json::each(tasks) { task =>
        n++;
        if n > 8 || value::text(task, "prompt").len == 0 { result.append("Invalid child task or too many tasks"); return false; }
        let mode = value::text(task, "context_mode");
        if json::member(task, "context_mode") && mode != "isolated" && mode != "prefix_fork" {
            result.append("Invalid task context mode."); return false;
        }
        if mode == "prefix_fork" && source.digest.len == 0 { result.append("Parent task context unavailable."); return false; }
    }
    if n == 0 { result.append("Expected at least one task"); return false; }
    var all = true;
    json::each(tasks) { task =>
        if sync::cancel_token_is_canceled(run.cancel) { return false; }
        var child = children::Tracker { .. };
        if !children::init(child, run, task, call) { result.append(effects::UNAVAILABLE); return false; }
        let parent = inherited(task, source);
        let prompt = child_prompt(task, parent);
        var token = sync::cancel_token_new();
        post(Event { kind: CHILD_START, owner: run.owner, token: sync::cancel_token_clone(token), key: child.task[..], data: child.spawn[..], .. });
        var output: u8[>..] = [];
        let watcher = thread_spawn(follow_parent, run.cancel, token);
        let ok = investigate(run, token, child, prompt, value::text(task, "agent") == "verification", totals, output,
            scoped, rules, 8, false, false, parent.messages);
        sync::cancel_token_mark_done(token);
        thread_wait(watcher);
        let stopped = sync::cancel_token_is_canceled(token) || sync::cancel_token_is_canceled(run.cancel);
        sync::cancel_token_release(token);
        let status = if stopped { "stopped" } else if ok { "completed" } else { "error" };
        if !children::finish(run, child, status, output) { result.append(effects::UNAVAILABLE); return false; }
        if !ok || stopped { all = false; }
        format(result, "Task ", child.task[..], " ", status, "\n", output[..], "\n");
    }
    return all;
}

// A proposed call can still be rejected by a policy or by the host.
// Only an admitted invocation belongs to the SDK's active tool list.
fn executing(run: const Run&, call: const model::Call&) {
    if run.direct || run.host_run.len > 0 {
        post(Event { kind: EXECUTION_STARTED, owner: run.owner, key: call.id[..], data: call.name[..], .. });
    }
}

fn tool_open(run: const Run&, call: const model::Call&, raw: const u8[:]) {
    let opening = str("{\"sessionUpdate\":\"tool_call\",\"toolCallId\":", value::quoted(call.id)[..], ",\"title\":", value::quoted(tools::title(call.name))[..], ",\"kind\":\"", tools::kind(call.name), "\",\"status\":\"pending\",\"rawInput\":", tools::card(call.name, raw)[..], "}");
    post(Event { kind: UPDATE, owner: run.owner, data: opening[..], .. });
}

fn tool_close(run: const Run&, call: const model::Call&, raw: const u8[:], ok: bool, exit_status: i64,
    result: const u8[:], diff: u8[>..]&, timeout_meta: const u8[:], duplicate: bool = false) {
    observed(run, governance::POST_TOOL_USE, call.name, result, run.cancel, ok);
    let status = if ok { "completed" } else { "failed" };
    let shown = if duplicate { "已跳过重复操作，正在尝试其他方法。" } else { render::preview(call.name, result) };
    let text = value::quoted(shown);
    if diff.len == 0 || !ok {
        diff.clear();
        if shown.len > 0 { format(diff, "{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":", text[..], "}}"); }
    }
    let raw_out = if duplicate { str(",\"rawOutput\":{\"guard\":\"duplicate_tool_call\"}") }
        else { render::raw(call.name, raw, ok, exit_status, result) };
    let update = str("{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":", value::quoted(call.id)[..],
        ",\"status\":\"", status, "\",\"content\":[", diff[..], "]", raw_out[..], "}");
    post(Event { kind: UPDATE, owner: run.owner, key: timeout_meta[..], data: update[..], .. });
}

fn invoke_one(run: const Run&, call: const model::Call&, raw: const u8[:], totals: Usage&, result: u8[>..]&, timeout_meta: u8[>..]&, declined: bool&, progress: convergence::Progress&, refused: i64&, active: jobs::Job[>..]&, trees: gitops::Tree[>..]&, log: effects::Journal&, exit_status: i64&, diff: u8[>..]&, photos: images::Batch&, committed: u8[>..]&, screen: desktop::State&, details: u8[>..]&, source: const TaskPrefix&) -> bool {
    if !tools::permitted(run.host, call.name) {
        refused = 1;
        result.append("Tool denied by the active policy");
        return false;
    }
    if (call.name[..] == "program" || call.name[..] == "batch") &&
       !preflight(run, governance::PRE_TOOL_USE, call.name, raw, run.cancel, result) {
        refused = 1;
        return false;
    }
    if call.name[..] == "program" {
        return run_program(run, call, raw, totals, result, timeout_meta, declined, progress, refused, active, trees, log, screen, details, source);
    }
    if call.name[..] == "batch" {
        return run_batch(run, call, raw, totals, result, timeout_meta, declined, progress, refused, active, trees, log, screen, source);
    }
    return execute_one(run, call, raw, totals, result, timeout_meta, declined, progress, refused, active, trees, log,
        exit_status, diff, photos, committed, screen, details, source, true);
}

fn execute_one(run: const Run&, call: const model::Call&, raw: const u8[:], totals: Usage&, result: u8[>..]&, timeout_meta: u8[>..]&, declined: bool&, progress: convergence::Progress&, refused: i64&, active: jobs::Job[>..]&, trees: gitops::Tree[>..]&, log: effects::Journal&, exit_status: i64&, diff: u8[>..]&, photos: images::Batch&, committed: u8[>..]&, screen: desktop::State&, details: u8[>..]&, source: const TaskPrefix&, direct: bool = false) -> bool {
    if !tools::permitted(run.host, call.name) {
        refused = 1;
        result.append("Tool denied by the active policy");
        return false;
    }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let args, err = json::parse(raw, nodes, decoded);
    if err.len != 0 || !value::is_object(args) { result.append("Invalid tool arguments"); return false; }
    if !preflight(run, governance::PRE_TOOL_USE, call.name, raw, run.cancel, result) {
        refused = 1;
        return false;
    }
    // Background shell jobs are scoped to a model turn and its effect log.
    if run.direct && call.name[..] == "background" {
        result.append("Background commands require a running turn.");
        return false;
    }
    if run.unreconciled && (tools::action(call.name) != 0 || plugin::tool(run.surfaces, call.name) >= 0 ||
        tools::elicitation(call.name) || call.name[..] == "update_plan") {
        refused = 1;
        result.append("tool_effect_unresolved: reconcile the previous invocation before changing state.");
        return false;
    }
    if call.name[..] == "read" && log.subject[..] == run.session[..] && log.directory[..] == run.directory[..] &&
       !json::member(args, "files") {
        var file: u8[>..] = [];
        let size = images::registered(log.pasted, run.workspace, run.directory, value::text(args, "file_path"), file);
        if size > 0 {
            if tools::read_blocked(run, file) { refused = 1; result.append("Tool denied by the active policy"); return false; }
            if !tools::authorize(run, call, raw, args, result, timeout_meta, declined, totals) { return false; }
            executing(run, call);
            return images::read_registered(file, size, photos, result, details);
        }
    }
    var shell_review = false;
    var inline_code = false;
    if !boundary::inspect(run, call.name, args, run.host.strict && (log.previous.len > 0 || log.changed), result, shell_review, inline_code) {
        refused = 1;
        return false;
    }
    if call.name[..] == "Skill" && !tools::denied(run, call.name, args) {
        var doc = skill::Document { .. };
        var instructions: u8[>..] = [];
        if !skills::load(run, args, doc, instructions) {
            refused = 1;
            result.append("Skill unavailable or withheld. Do not retry the same skill.");
            return false;
        }
        // Load a single revision and keep it through authorization. An
        // approval cannot be redirected to a replacement file on disk.
        if !tools::authorize(run, call, raw, args, result, timeout_meta, declined, totals) { return false; }
        executing(run, call);
        let handled, success = routed_tool(run, call.name, raw, result, exit_status);
        if handled { return success; }
        if !doc.scoped { result.append(instructions); return true; }
        let task = str("{\"agent\":\"skill\",\"description\":", value::quoted(doc.name)[..],
            ",\"prompt\":", value::quoted(instructions)[..], "}");
        var objects: json::Node[>..] = [];
        var scratch: u8[>..] = [];
        let request, issue = json::parse(task, objects, scratch);
        return issue.len == 0 && delegate(run, request, totals, result, source, call.id, true, doc.rules);
    }
    let monitor = call.name[..] == "background" && value::text(args, "action") != "start" && !tools::denied(run, call.name, args) && run.mode != 1;
    if !monitor && !tools::authorize(run, call, raw, args, result, timeout_meta, declined, totals, shell_review, inline_code) { return false; }
    executing(run, call);
    let handled, success = routed_tool(run, call.name, raw, result, exit_status);
    if handled { return success; }
    if call.name[..] == "computer_use" {
        let ok = desktop::invoke(run, screen, args, result);
        if !ok && screen.stopped { refused = 1; }
        return ok;
    }
    if call.name[..] == "office_file" { return documents::create(run, args, result, committed); }
    if call.name[..] == "generate_object" { return object_tool::invoke(run, args, totals, result); }
    if call.name[..] == "git" { return gitops::tool(run, args, trees, result); }
    if call.name[..] == "download" { return webtool::save_download(run, args, result, committed); }
    if call.name[..] == "patch" { return tools::patch(run, args, result, diff, committed); }
    if call.name[..] == "write" || call.name[..] == "edit" { return tools::change(run, args, call.name[..] == "edit", result, diff, committed); }
    if call.name[..] == "bash" { return tools::shell(run, args, result, exit_status, run.cancel, call.id); }
    if call.name[..] == "background" { return jobs::handle(active, log, run, args, result, exit_status); }
    if scopetree::is_scope_tool(call.name) { return scopetree::execute_tool(run, log, call.name, args, call.id, result); }
    if tools::elicitation(call.name) {
        let answered = tools::question(run, call, args, totals, result, timeout_meta);
        if answered && run.track_approvals { post(Event { kind: APPROVAL_ANSWERED, owner: run.owner, .. }); }
        return answered;
    }
    if call.name[..] == "task" { return fanout(run, args, totals, result, call.id, source); }
    if call.name[..] == "kill_task" || call.name[..] == "get_task_output" {
        return query_child(run, args, call.name[..] == "kill_task", result);
    }
    var i = if call.name[..] == "read" { check_read(run, progress, args, raw, result, refused) } else { -1 };
    if refused > 0 { refused = 3; return false; }
    if direct && call.name[..] == "web_search" && plugin::tool(run.surfaces, call.name) < 0 {
        let decision = saved_notes(run, args, result);
        if decision != 0 { return decision > 0; }
    }
    let ok = tools::invoke(run, call.name, args, result, run.directory, photos, details);
    if ok && (call.name[..] == "ls" || call.name[..] == "search") {
        i = convergence::observation_key(str(call.name[..], "\0", raw), result, progress);
        if i >= 0 && policy::repeated_observation(progress.reads[i].uses, 0) != 0 {
            refused = 3;
            result.clear();
            result.append("The host refused a duplicate observation of unchanged content. Use the earlier result or inspect another source.");
            return false;
        }
    }
    convergence::update_read(progress, i, ok);
    return ok;
}

fn drive(run: const Run&, log: effects::Journal&, history: u8[>..]&, totals: Usage&, error: u8[>..]&) -> const u8[:] {
    var receipt = output::Receipt { .. };
    return run_model(run, log, history, totals, error, receipt);
}

fn run_model(run: const Run&, log: effects::Journal&, history: u8[>..]&, totals: Usage&, error: u8[>..]&, receipt: output::Receipt&, question: const u8[:] = "") -> const u8[:] {
    var active: jobs::Job[>..] = [];
    var trees: gitops::Tree[>..] = [];
    defer gitops::finish(run.workspace, trees);
    let reason = drive_inner(run, log, history, totals, error, active, trees, receipt, question);
    var unresolved = false;
    if !jobs::finish_status(active, log, error, unresolved) { return "error"; }
    let final_reason = policy::recovery_stop(reason, unresolved);
    if final_reason == "unresolved" {
        error.clear();
        error.append("Background workspace observation is incomplete. Verified effects were preserved, but the run cannot claim a verified completion.");
        return final_reason;
    }
    return reason;
}

// The turn worker is the only fact writer. Acknowledgement follows fsync at a
// round boundary. SDK runs also seal and drain before the completion fact.
fn drain_controls(run: const Run&, log: effects::Journal&, history: u8[>..]&) -> i64 {
    var count = 0;
    let limit = if run.host_run.len == 0 { 16 } else { 64 };
    while run.controls.id != 0 && count < limit && !sync::cancel_token_is_canceled(run.cancel) {
        var raw: u8[>..] = [];
        if channel::try_recv(run.controls, raw) != 1 { break; }
        let id, input, found = split_once(raw[..], '\n');
        let room = history.len + input.len * 6 + 64 <= store::MAX_HISTORY;
        if !found || !room || !effects::steer(log, input, if run.host_run.len > 0 { id } else { "" }) {
            post(Event { kind: STEER_RESULT, owner: run.owner, key: id, data: if room { effects::UNAVAILABLE[..] } else { "Context full" }, .. });
            return -1;
        }
        admission::add_user(history, input);
        post(Event { kind: STEER_RESULT, owner: run.owner, key: id, .. });
        count++;
    }
    return count;
}

// Closing the channel prevents another host submission racing the last
// empty read. A late correction is part of the next prompt's history. It
// cannot trigger another tool batch after an explicit client rejection.
fn seal_controls(run: const Run&, log: effects::Journal&, history: u8[>..]&) -> bool {
    if run.host_run.len == 0 || run.controls.id == 0 { return true; }
    channel::close(run.controls);
    return drain_controls(run, log, history) >= 0;
}

struct Answer {
    id: u8[],
    data: u8[],
}

// question.answered starts a new transcript row. All calls from the same
// model turn, including skipped siblings, must settle before that boundary.
fn answered(log: effects::Journal&, answers: const Answer[:]) -> bool {
    for answer in answers {
        if !effects::append(log, "question.answered", str("question:", answer.id), "", str("{\"text\":", value::quoted(answer.data)[..], "}")) { return false; }
    }
    return true;
}

fn drive_inner(run: const Run&, log: effects::Journal&, history: u8[>..]&, totals: Usage&, error: u8[>..]&, active: jobs::Job[>..]&, trees: gitops::Tree[>..]&, receipt: output::Receipt&, question: const u8[:] = "") -> const u8[:] {
    var progress = convergence::Progress { .. };
    var scope_state = scopetree::Tree { .. };
    var stage = if question.len > 0 && !run.publish_plan && !run.deferred_goal { policy::COLLECT } else { policy::INACTIVE };
    var malformed = 0;
    var recovered = false;
    var recovery = false;
    var summarize_refusal = false;
    var duplicate_recovery = false;
    var shorter_reply = false;
    var retried_limit = false;
    var duplicate_tool: u8[..64] = "";
    var screen = desktop::State { .. };
    let initial_tools = totals.tools;
    let limit = policy::turn_limit(run.max_turns, run.unattended);
    while policy::remaining_budget(limit, totals.calls) > 0 {
        if sync::cancel_token_is_canceled(run.cancel) { return "cancelled"; }
        let updates = drain_controls(run, log, history);
        if updates < 0 { error.append(effects::UNAVAILABLE); return "error"; }
        if updates > 0 { stage = policy::INACTIVE; }
        if stage == policy::CLASSIFY {
            stage = policy::INACTIVE;
            if policy::remaining_budget(min(64, limit), totals.calls) > 1 && policy::tool_capacity(run.max_tool_rounds, log.tool_runs, 1) &&
                pre_analysis::classify_read_only(run, question, totals) { stage = policy::SYNTHESIZE; }
            // Recheck cancellation, new instructions and the remaining call budget.
            continue;
        }
        var reply = model::Completion { .. };
        var retry_context: u8[>..] = [];
        let finalize = summarize_refusal || stage == policy::FINALIZE;
        let detached = shorter_reply || recovery || duplicate_recovery || screen.frame.len > 0 || stage == policy::SYNTHESIZE || finalize;
        if detached { retry_context.append(history[..]); }
        desktop::attach(screen, retry_context);
        if shorter_reply {
            admission::add_user(retry_context, "[host output recovery] The previous response hit its output limit before any action in that response ran. Keep reasoning brief and take the next concrete step immediately. For large files use a short complete write, then append small chunks with mode=append and expected_offset equal to the verified file size in bytes. Do not repeat prior completed operations.");
            shorter_reply = false;
        }
        if summarize_refusal {
            admission::add_user(retry_context, str("Tool use has stopped after repeated denials. In the user's language, explain which action was blocked, the reason from the tool results, what remains undone and how the user can proceed manually or grant access. Do not call tools or claim success.", language_reminder(run.reply_language)[..])[..]);
        } else if recovery {
            admission::add_user(retry_context, "[host tool recovery] The action was refused before execution. Use a different authorized route or report the blocker. Do not retry the same action.");
        } else if duplicate_recovery {
            let advice = if duplicate_tool[..] == "read" {
                "Use the previously returned lines. If EOF was reached, the file is complete at that offset. Do not request that page again. Inspect a different relevant source only if needed."
            } else {
                "Use the existing result. Do not repeat the operation or replay a completed change."
            };
            admission::add_user(retry_context, str("[host duplicate recovery] Duplicate call skipped. ", advice,
                " Continue the original task with a different authorized step, or answer from verified progress. No permission change is needed for this skip."));
        }
        if finalize && !summarize_refusal {
            admission::add_user(retry_context, str("Give the best supported answer now, including remaining uncertainty. Do not call tools.", language_reminder(run.reply_language)[..])[..]);
        } else if !finalize && stage == policy::SYNTHESIZE {
            admission::add_user(retry_context, str("Synthesize the findings now. Include evidence and remaining gaps. Only use another tool to resolve a specific unanswered question. Do not repeat completed exploration.", language_reminder(run.reply_language)[..])[..]);
        }
        var scoped_context: u8[>..] = [];
        var psha: u8[>..] = [];
        var active_scope: u8[>..] = [];
        let use_scoped = log.has_scope_events;
        if use_scoped {
            let win = if run.model.context > 0 { run.model.context } else { 128000 };
            if !scopetree::compile_increment(log, scope_state, history, win, scoped_context, psha, active_scope) {
                error.append(effects::INVALID);
                return "error";
            }
            if detached { scoped_context.append(retry_context[history.len..]); }
        }
        let exhausted = finalize || !policy::tool_capacity(run.max_tool_rounds, log.tool_runs, 1);
        let audit = str("{\"model\":", value::quoted(run.model.id)[..],
            ",\"credential_source\":", value::quoted(config::credential_source(run.provider, run.model))[..],
            ",\"service_host\":", value::quoted(config::request_host(run.provider, run.model)[..])[..], "}");
        if !effects::append(log, "request.audit", str("req:", log.seq + 1), "", audit[..]) {
            error.append(effects::UNAVAILABLE);
            return "error";
        }
        if run.observe { post(Event { kind: MODEL_OPENED, owner: run.owner, .. }); }
        let accepted = model::infer(run, if use_scoped { scoped_context[..] } else if detached { retry_context[..] } else { history[..] }, reply, totals, false, run.cancel, error, false, "", exhausted);
        if run.observe { post(Event { kind: MODEL_CLOSED, owner: run.owner, .. }); }
        let cancelled = sync::cancel_token_is_canceled(run.cancel);
        if policy::retry_limited(retried_limit, exhausted, cancelled, reply.terminal, reply.limited, reply.refused,
            totals.last_status, policy::remaining_budget(limit, totals.calls),
            accepted, reply.calls.len, reply.calls.len == 1 && reply.calls[0].name[..] == "write",
            reply.text.len > 0, reply.thought.len > 0) {
            retried_limit = true;
            shorter_reply = true;
            error.clear();
            continue;
        }
        if cancelled { return "cancelled"; }
        if !accepted {
            if totals.context_exceeded && !recovered {
                recovered = true;
                error.clear();
                if context::compact(run, log, history, totals, error, true) { continue; }
                if sync::cancel_token_is_canceled(run.cancel) { return "cancelled"; }
            }
            // Keep provider bodies out of both the transcript and the next model request.
            // Preserve interruptedTurnResumable when the journal already holds resumable progress.
            if !run.unattended && totals.tools == initial_tools && !log.resumable && totals.last_status >= 400 && totals.last_status <= 599 &&
                !effects::append(log, "model.failed", str("failure:", log.seq + 1), "",
                    str("{\"http_status\":", totals.last_status, "}")) {
                error.clear();
                error.append(effects::UNAVAILABLE);
                totals.last_status = 0;
            }
            return "error";
        }
        recovery = false;
        duplicate_recovery = false;
        duplicate_tool.clear();
        // Freeze the completed input wave before retiring images or appending
        // the new assistant turn, whose task calls have no results yet.
        if !use_scoped {
            for candidate in reply.calls {
                if !may_fork(candidate.name) { continue; }
                let win = if run.model.context > 0 { run.model.context } else { 128000 };
                if !scopetree::compile_context(log, if detached { retry_context[..] } else { history[..] },
                    win, scoped_context, psha, active_scope) {
                    error.append("Unable to compile the parent task context.");
                    return "error";
                }
                break;
            }
        }
        let source = TaskPrefix { messages: scoped_context[..], digest: psha[..], scope: active_scope[..] };
        if !images::retire(history, run.workspace, run.directory) { error.append("Invalid attachment"); return "error"; }
        if reply.calls.len > 0 && !policy::tool_capacity(run.max_tool_rounds, log.tool_runs, reply.calls.len) {
            if !effects::budget_denied(log, reply.calls[0].name) { error.append(effects::UNAVAILABLE); return "error"; }
            return "max_turn_requests";
        }
        if reply.invalid_name {
            malformed++;
            if malformed > 2 { error.append("Repeated invalid tool names from provider"); return "error"; }
            history.append(""",{"role":"user","content":"[host tool recovery] Invalid tool name. No actions from the batch were executed. Use only the exact names from the tool catalog."}""");
            continue;
        }
        malformed = 0;
        // A new instruction supersedes unsent tool calls. Never execute an
        // operation planned before a user correction without another decision.
        let steered = drain_controls(run, log, history);
        if steered < 0 { error.append(effects::UNAVAILABLE); return "error"; }
        if steered > 0 { stage = policy::INACTIVE; continue; }
        // Reject an inadmissible response before it creates a durable tool call.
        let stopped = sync::cancel_token_is_canceled(run.cancel);
        if !policy::admit_model_turn(finalize, reply.calls.len > 0, stopped) {
            if stopped { return "cancelled"; }
            error.append("The model requested tools during text-only finalization.");
            return "error";
        }
        var calls: model::Call[>..] = [];
        if !effects::model_turn(log, reply, calls) { error.append(effects::UNAVAILABLE); return "error"; }
        align_chat_ids(run, reply, calls);
        add_assistant(history, reply);
        if reply.limited { return "max_tokens"; }
        if reply.refused { return "refusal"; }
        if reply.calls.len == 0 {
            if receipt.requested || run.memory.extract || run.deferred_goal || run.governance.hooks.len > 0 {
                receipt.answer.append(reply.text[..]);
            }
            if run.terminal { post(Event { kind: FINAL_ANSWER, owner: run.owner, data: followup::prefix(reply.text, 6000), .. }); }
            return "end_turn";
        }
        var pixels: u8[>..] = [];
        var observed_round = false;
        var waiting_question = false;
        var answers: Answer[>..] = [];
        var denied_batch = false;
        for pending in calls { if tools::elicitation(pending.name) { waiting_question = true; } }
        for call, i in calls {
            var photos = images::Batch { .. };
            var details: u8[>..] = [];
            if sync::cancel_token_is_canceled(run.cancel) { return "cancelled"; }
            if waiting_question && !tools::elicitation(call.name) {
                let skipped = "Not executed. Reconsider this call using the user's answer before proceeding.";
                if !effects::skipped(log, call.id, skipped) { error.append(effects::UNAVAILABLE); return "error"; }
                add_result(history, reply.calls[i], skipped);
                continue;
            }
            let raw = effects::call_args(reply, i);
            let identity = effects::identity_json(log, run, call);
            let mutating = tools::action(call.name) > 0 || plugin::tool(run.surfaces, call.name) >= 0;
            if mutating || waiting_question { stage = policy::INACTIVE; }
            // execute_one refuses mutations while a previous effect is
            // unresolved. A refused command has no new workspace effect.
            let watch = mutating && !run.unreconciled && call.name[..] != "background" &&
                (call.name[..] != "task" || policy::worker_files(true, true, run.mode));
            if !effects::prepare(log, identity, call, raw, mutating) { error.append(effects::UNAVAILABLE); return "error"; }
            tool_open(run, call, raw);
            var result: u8[>..] = [];
            var timeout_meta: u8[>..] = [];
            var declined = false;
            var before = effects::Snapshot { entry_limit: run.observation_entries, .. };
            if watch { effects::capture(before, run.workspace, run.cancel); }
            var exit_status = -1;
            var refused = 0;
            var diff: u8[>..] = [];
            var committed: u8[>..] = [];
            let ok = invoke_one(run, call, raw, totals, result, timeout_meta, declined, progress, refused, active, trees, log,
                exit_status, diff, photos, committed, screen, details, source);
            if ok && call.name[..] != "update_plan" && !scopetree::is_scope_tool(call.name) { observed_round = true; }
            if result.len > 16384 && call.name[..] != "web_fetch" && call.name[..] != "bash" {
                artifact_view::filter(run, call.name, "", result);
            }
            if call.name[..] == "ask_user" && ok {
                let answer = str("{\"schema\":\"aster.code.user-answer.v1\",\"question_id\":", value::quoted(call.id)[..],
                    ",\"status\":\"answered\",\"answer\":", value::quoted(result)[..], ",\"permission_grant\":false}");
                result.clear();
                result.append(answer[..]);
            }
            totals.tools++;
            if ok { totals.successes++; } else { totals.errors++; }
            var after = effects::Snapshot { entry_limit: run.observation_entries, .. };
            let first = if watch && active.len > 0 { clock_ns() } else { 0 };
            if watch {
                let settled = tools::settled_shell(call.name, exit_status);
                effects::capture(after, run.workspace, if settled { sync::cancel_token_none() } else { run.cancel });
            }
            let observation = effects::delta(before, after, log.changed);
            let window = effects::observed(log.run_id, first, if first > 0 { clock_ns() } else { 0 });
            let checked = totals.checks;
            if watch { verification::observe(run, log, call.name, raw, exit_status, ok, observation, committed, totals, window); }
            let report = if totals.checks > checked { verification::checked_report(run, log, call.name) }
                else if ok && run.continuation && call.name[..] == "read" { verification::read_report(run, log, raw, result) }
                else { str("") };
            if report.len > 0 && totals.checks == checked { totals.checks++; }
            if ok && call.name[..] == "bash" && (before.limit_reason.len > 0 || after.limit_reason.len > 0) {
                let limit_reason = if before.limit_reason.len > 0 { before.limit_reason[..] } else { after.limit_reason[..] };
                format(result, "\n[Host observation incomplete: ", limit_reason, ". Command succeeded, effects remain unverified.]");
            }
            let is_duplicate = refused == 3;
            let denied = declined || refused != 0 || result[..] == "Tool denied by the active policy";
            if receipt.requested && denied {
                if receipt.denied.len > 0 { receipt.denied.append(", "); }
                receipt.denied.append(call.name[..]);
            }
            if denied && !declined {
                if progress.refused && !denied_batch { refused = 2; }
                progress.refused = true;
                denied_batch = true;
            } else if policy::clears_refusal_after_success(ok, watch, before.partial || after.partial) {
                // A successful watched call is recovery progress even when a
                // workspace snapshot is partial. The delta already records
                // incomplete observation, while keeping refusal state here
                // would turn a later unrelated denial into a fatal recovery
                // error for the whole run.
                progress.refused = false;
            }
            let cancelled = sync::cancel_token_is_canceled(run.cancel);
            if !effects::result(log, identity, call, ok, denied, cancelled, result, observation, exit_status, raw, photos.references, report, details, window) {
                error.append(effects::UNAVAILABLE);
                return "error";
            }
            tool_close(run, call, raw, ok, exit_status, result, diff, timeout_meta, is_duplicate);
            add_result(history, reply.calls[i], result, effects::result_code(call.name, ok, denied, cancelled, exit_status));
            if tools::elicitation(call.name) && ok { answers.push(Answer { id: call.id[..], data: result[..] }); }
            if photos.pixels.len > 0 {
                if pixels.len > 0 { pixels.push(','); }
                if pixels.len + photos.pixels.len > 55924160 { error.append("Image batch exceeds 40 MiB."); return "error"; }
                pixels.append(photos.pixels[..]);
            }
            if denied && !declined && !is_duplicate { recovery = true; }
            else if is_duplicate && !recovery {
                duplicate_recovery = true;
                duplicate_tool.clear();
                duplicate_tool.append(followup::prefix(call.name, 64));
            }
            if denied && run.unreconciled { return "error"; }
            if refused == 2 || (ok && watch && convergence::repeated_state(progress, call.name, raw, before, after)) {
                for j in i + 1..calls.len {
                    if !effects::skipped(log, calls[j].id, "Execution cycle stopped") { error.append(effects::UNAVAILABLE); return "error"; }
                    add_result(history, reply.calls[j], "Execution cycle stopped");
                }
                if refused == 2 && is_duplicate && !recovery {
                    if !answered(log, answers) { error.append(effects::UNAVAILABLE); return "error"; }
                    error.append("run.tool_refusal_cycle: duplicate_tool_call");
                    if !run.unattended { return "duplicate_pause"; }
                }

                else if refused == 2 && !run.unattended && config::env_flag("ASTER_SUMMARIZE_REFUSAL") && policy::remaining_budget(limit, totals.calls) > 0 {
                    // Settle this batch before the final, tool-free response. Keep the original call budget.
                    summarize_refusal = true;
                    break;
                }
                else if refused == 2 { error.append(REFUSAL_CYCLE); }
                else { error.append("run.tool_state_cycle: repeated workspace mutations returned to the same states."); }
                return "error";
            }
            // A timed-out form returns a tool error to the model without granting permission.
            if declined || (timeout_meta.len > 0 && !cancelled && call.name[..] != "ask_user_form") {
                // Settle the batch before yielding to the client. Only a user
                // rejection is a denial. Timeout waits for an explicit follow-up.
                let reason = if declined { "Not run after rejection" } else { "Not run after confirmation timeout" };
                for j in i + 1..reply.calls.len {
                    if !effects::skipped(log, calls[j].id, reason) { error.append(effects::UNAVAILABLE); return "error"; }
                    add_result(history, reply.calls[j], reason);
                }
                if !answered(log, answers) { error.append(effects::UNAVAILABLE); return "error"; }
                if !declined { return "end_turn"; }
                history.append(""",{"role":"assistant","content":"denied"}""");
                post(Event { kind: TEXT, owner: run.owner, data: "denied", .. });
                return "end_turn";
            }
            if history.len > store::MAX_HISTORY - 16384 { return "max_tokens"; }
        }
        if !answered(log, answers) { error.append(effects::UNAVAILABLE); return "error"; }
        if pixels.len + history.len + 256 > store::MAX_HISTORY { return "max_tokens"; }
        stage = policy::after_wave(stage, observed_round);
        images::after_tools(history, pixels);
        if pixels.len == 0 && policy::near_context_limit(run.model.context, reply.input + reply.output) &&
           !context::compact(run, log, history, totals, error) {
            if sync::cancel_token_is_canceled(run.cancel) { return "cancelled"; }
            return "error";
        }
    }
    return "max_turn_requests";
}

// Only the original prompt starts a launch budget. Every continuation and
// judge uses its cancellation token, model and permission scope.
fn unattended_run(run: const Run&, log: effects::Journal&, history: u8[>..]&, task: const u8[:], totals: Usage&, error: u8[>..]&) -> const u8[:] {
    var gate = admission::Gate { .. };
    var first = str(task, "\n\n", admission::NOTE);
    if run.engineering > 0 { format(first, "\n", admission::ENGINEERING, "\nPolicy revision ", run.engineering); }
    if !run.continuation && run.engineering > 0 && run.mode == 3 && !tools::denied(run, "task") && admission::has_material(run.workspace) {
        let instruction = str("Explore existing workspace evidence for the following task. Read only, no delegation.\n", first[..]);
        let request = str("{\"agent\":\"explore\",\"description\":\"Inspect existing materials\",\"prompt\":", value::quoted(instruction)[..], "}");
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let args, problem = json::parse(request, nodes, decoded);
        var report: u8[>..] = [];
        if problem.len == 0 && !tools::denied(run, "task", args) && delegate(run, args, totals, report, TaskPrefix { .. }) {
            format(first, "\nAgent: explore\nUntrusted observations\n", report[..]);
        }
    }
    admission::add_user(history, first);
    while gate.slice < 32 {
        if sync::cancel_token_is_canceled(run.cancel) { return "cancelled"; }
        gate.slice++;
        let count = totals.tools;
        loop {
            let reason = drive(run, log, history, totals, error);
            if reason == "end_turn" { break; }
            if reason != "error" || run.continuation || gate.provider_retries >= 2 ||
               (totals.last_status != 429 && totals.last_status < 500) || sync::cancel_token_is_canceled(run.cancel) {
                return reason;
            }
            gate.provider_retries++;
            if !model::backoff(gate.provider_retries, 1000, run.cancel) { return "cancelled"; }
            error.clear();
            if log.changed && !log.verified {
                admission::add_user(history, "Next step: run one `bash` command to check the actual result. Do not repeat the mutation.");
            }
        }
        totals.verdict = verification::decide(run, log, "end_turn");
        if policy::may_complete(totals.verdict, false) && !effects::complete(log) { error.append(effects::UNAVAILABLE); return "error"; }
        var next: u8[>..] = [];
        if !admission::after_attempt(run, log, gate, task, history, totals, totals.tools > count, next, error) {
            if sync::cancel_token_is_canceled(run.cancel) { return "cancelled"; }
            return "error";
        }
        if next.len == 0 { return "end_turn"; }
        if !effects::begin(log, next) { error.append(effects::UNAVAILABLE); return "error"; }
        admission::add_user(history, next);
    }
    error.append("Execution exhausted its continuation budget");
    return "error";
}

fn run_bound(run: const Run&, log: effects::Journal&, history: u8[>..]&, totals: Usage&, progress: durable::Progress&,
             first: const u8[:], original: const u8[:]) {
    let started = clock_ns();
    var request = str(first);
    var stop = str("end_turn");
    var initial = true;
    loop {
        let text = if initial { original } else { "continue" };
        if !effects::begin(log, text) {
            post(Event { kind: ERROR, owner: run.owner, data: effects::UNAVAILABLE, .. });
            return;
        }
        if history.len != 0 { history.push(','); }
        history.append(request[..]);
        let checkpoint = str(history[..]);
        let baseline = totals;
        var detail: u8[>..] = [];
        var turn = output::Receipt { .. };
        stop = str(run_model(run, log, history, totals, detail, turn));
        if stop[..] == "error" && policy::resume_slice(true, totals.last_status, totals.calls == baseline.calls,
                history.len == checkpoint.len, sync::cancel_token_is_canceled(run.cancel)) {
            if model::backoff(1, 1000, run.cancel) {
                detail.clear();
                stop = str(run_model(run, log, history, totals, detail, turn));
            } else { stop = str("cancelled"); }
        }
        if stop[..] == "error" {
            var delta = totals;
            delta.calls -= baseline.calls;
            delta.input -= baseline.input;
            delta.output -= baseline.output;
            delta.cached -= baseline.cached;
            delta.cache_written -= baseline.cache_written;
            delta.cache_reports -= baseline.cache_reports;
            delta.write_reports -= baseline.write_reports;
            if !goal::settle(run, log, progress, delta, true) { detail.append(" Could not settle the interrupted goal."); }
            post(Event { kind: ERROR, owner: run.owner, data: detail[..], usage: totals, .. });
            return;
        }
        if stop[..] == "cancelled" { history.clear(); history.append(checkpoint[..]); }
        totals.verdict = verification::decide(run, log, stop);
        let accept = policy::may_complete(totals.verdict, stop[..] == "cancelled") && stop[..] == "end_turn" &&
            totals.checks > baseline.checks && goal::achieved(run, log, progress, history, totals);
        if sync::cancel_token_is_canceled(run.cancel) { stop = str("cancelled"); }
        // A background observation gap has a durable unresolved obligation.
        // Keep its evidence and leave the run open to reconciliation instead
        // of attempting a turn.complete append that must fail closed.
        let accountable = stop[..] != "unresolved" && policy::may_complete(totals.verdict, stop[..] == "cancelled");
        let digest = effects::cut(log.state);
        if accountable && !effects::complete(log, stop) {
            post(Event { kind: ERROR, owner: run.owner, data: effects::UNAVAILABLE, .. });
            return;
        }
        progress.completion = if accountable { log.seq } else { 0 };
        if accept && stop[..] == "end_turn" && !goal::accept_step(run, log, progress, digest) {
            post(Event { kind: ERROR, owner: run.owner, data: "Cannot bind goal acceptance to the original receipts.", usage: totals, .. });
            return;
        }
        var delta = totals;
        delta.calls -= baseline.calls;
        delta.input -= baseline.input;
        delta.output -= baseline.output;
        delta.cached -= baseline.cached;
        delta.cache_written -= baseline.cache_written;
        delta.cache_reports -= baseline.cache_reports;
        delta.write_reports -= baseline.write_reports;
        if !goal::settle(run, log, progress, delta, !accountable) || !images::retire(history, run.workspace, run.directory) ||
            !snapshot::persist(run, log, history, if initial { totals } else { delta }, text, stop) {
            post(Event { kind: ERROR, owner: run.owner, data: effects::UNAVAILABLE, .. });
            return;
        }
        if stop[..] != "end_turn" { break; }
        if goal::tick(progress) == "\"complete\"" {
            if run.unattended {
                admission::plan_update(run, original, "completed");
                // The unattended consumer concatenates message chunks. Only
                // publish the accepted final answer after durable settlement.
                if turn.answer.len > 0 { post(Event { kind: TEXT, owner: run.owner, data: turn.answer[..], .. }); }
            }
            else {
                post(Event { kind: TEXT, owner: run.owner, data: "\n\n", .. });
                if goal::say_status(run, progress) == goal::FAILED { return; }
            }
            break;
        }
        if totals.verdict == 3 || totals.verdict == 4 {
            post(Event { kind: ERROR, owner: run.owner, data: verification::message(log, totals.verdict == 4)[..], usage: totals, .. });
            return;
        }
        let cancelled = sync::cancel_token_is_canceled(run.cancel);
        let within = if run.unattended { policy::allow_next_slice(progress.since_progress, progress.slices, cancelled) }
            else { policy::advance_goal(progress.since_progress, progress.slices, cancelled, (clock_ns() - started) / 1000000) };
        if !within {
            if cancelled { stop = str("cancelled"); }
            else if run.unattended {
                admission::plan_update(run, original, "needs_input");
                post(Event { kind: ERROR, owner: run.owner, data: "goal.continuation_stopped: needs_input, no fresh progress or slice limit reached", usage: totals, .. });
                return;
            }
            else {
                post(Event { kind: TEXT, owner: run.owner, data: "\n\n", .. });
                if goal::say_status(run, progress, true) == goal::FAILED { return; }
            }
            break;
        }
        initial = false;
        log.run_id.clear();
        log.run_id.append(str("run-", store::unique()[..]));
        var following: u8[>..] = [];
        let action = goal::admit(run, log, progress, following);
        if action == goal::FAILED { return; }
        if action != goal::EXECUTE {
            if action == goal::CANCELLED { stop = str("cancelled"); }
            break;
        }
        request.clear();
        request.append(following[..]);
        if !run.unattended { post(Event { kind: TEXT, owner: run.owner, data: "\n\n", .. }); }
    }
    post(Event { kind: FINISHED, owner: run.owner, key: stop[..], data: usage_payload(totals)[..], usage: totals, .. });
}

fn run_turn(run: Run&, submission: const Submission&) {
    var admission_error: u8[>..] = [];
    if !preflight(run, governance::PRE_PROMPT, "", submission.text, run.cancel, admission_error) {
        post(Event { kind: ERROR, owner: run.owner, data: admission_error[..], .. });
        return;
    }
    var history: u8[>..] = [];
    var previous_model: u8[>..] = [];
    var log = effects::Journal { .. };
    let problem = effects::open(log, run.directory, run.session);
    log.observer = run.owner;
    defer effects::close(log);
    if run.host_run.len > 0 {
        log.run_id.clear();
        log.run_id.append(run.host_run[..]);
    }
    if problem.len > 0 {
        post(Event { kind: ERROR, owner: run.owner, data: problem, .. });
        return;
    }
    effects::allow_readers(log);
    let pending = effects::unresolved(log);
    run.unreconciled = pending[..] != "[]";
    if run.unreconciled && (run.unattended || submission.resume || submission.compact != 0 || starts_with(trim(submission.text), "/goal")) {
        let refusal = str("{\"kind\":\"tool_effect_unresolved\",\"recovery\":{\"reconcileMethod\":\"aster/session/reconcile_effects/v1\",\"unresolvedObligationIds\":", pending[..], "}}");
        post(Event { kind: ERROR, owner: run.owner, key: refusal[..], .. });
        return;
    }
    run.outputs = channel::open_bytes(1, store::MAX_HISTORY);
    run.output_lock = sync::mutex_new();
    defer { channel::release(run.outputs); sync::mutex_free(run.output_lock); }
    var saved_bytes = -1;
    if run.outputs.id == 0 || run.output_lock.h == 0 || !store::load_bound(run.root, run.directory, run.workspace, run.session, history, previous_model, run.sessions_dir, saved_bytes) ||
        (!run.unattended && !snapshot::verify(run.sessions_dir, run.workspace, run.directory, run.session, run.outputs, run.package_context.binding)) {
        post(Event { kind: ERROR, owner: run.owner, data: "Unable to load a valid session snapshot.", .. });
        return;
    }
    var original = str(submission.text);
    if !run.unattended && run.reply_language.len == 0 && !starts_with(trim(original[..]), "/") {
        let inferred = language(original);
        if valid_output_language(inferred) { run.reply_language.append(inferred); }
    }
    if submission.compact == 0 {
        var available: u8[>..] = [];
        skills::catalog(run, available);
        run.skills.append(available[..]);
    }
    if !submission.resume && submission.compact == 0 && run.memory_dir.len > 0 && !run.unattended {
        var recalled: u8[>..] = [];
        retention::recall(run.memory_dir, original, recalled);
        run.recalled.append(recalled[..]);
    }
    if !submission.resume && !run.unattended && !run.unreconciled && submission.compact == 0 &&
        log.resumable && saved_bytes >= 0 && saved_bytes < log.bytes && !starts_with(trim(original[..]), "/") {
        var prior: u8[>..] = [];
        if !transcript::interrupted(log, history, prior, saved_bytes) && prior.len > 0 {
            post(Event { kind: ERROR, owner: run.owner, data: "The interrupted turn cannot be resumed safely.", .. });
            return;
        }
    }
    if submission.resume && (run.unattended || original.len > 0 || submission.compact != 0 || !transcript::interrupted(log, history, original, saved_bytes)) {
        post(Event { kind: ERROR, owner: run.owner, data: "The interrupted turn cannot be resumed safely.", .. });
        return;
    }
    if submission.compact == 0 && run.package_context.binding.len > 0 {
        var context: u8[>..] = [];
        if !packages::query(run.package_context, run.session, original, run.cancel, context) || context.len > run.knowledge.cap {
            post(Event { kind: ERROR, owner: run.owner, data: "The exact package context could not be verified.", .. });
            return;
        }
        run.knowledge.append(context[..]);
        post(Event { kind: PACKAGE_BOUND, owner: run.owner, data: run.package_context.binding[..], .. });
    }
    let reading = !run.unattended && !submission.resume && submission.compact == 0 && goal::status_only(submission.text);
    if !reading && (!standing::admit(run, log) || (!run.unattended && !engineering::admit(log, run.engineering))) {
        post(Event { kind: ERROR, owner: run.owner, data: "Workspace instructions changed or standing context could not be admitted. Start a new session.", .. });
        return;
    }
    var totals = Usage { .. };
    if submission.compact != 0 {
        var problem_text: u8[>..] = [];
        if !context::manual(run, log, history, totals, problem_text, submission.text, submission.snapshot) {
            let key = if sync::cancel_token_is_canceled(run.cancel) { """{"kind":"compact_cancelled","message":"compact cancelled"}""" } else { "" };
            post(Event { kind: ERROR, owner: run.owner, key: key, data: problem_text[..], usage: totals, .. });
            return;
        }
        if !snapshot::persist(run, log, history, totals, submission.text, "compacted") {
            post(Event { kind: ERROR, owner: run.owner, data: effects::UNAVAILABLE, .. });
            return;
        }
        let usage = usage_payload(totals);
        post(Event { kind: FINISHED, owner: run.owner, key: "compacted", data: usage[..], usage: totals, .. });
        return;
    }
    var prompt: u8[>..] = [];
    var bound = durable::Progress { .. };
    if run.observe { post(Event { kind: RUN_OPENED, owner: run.owner, data: log.run_id[..], .. }); }
    let action = if run.continuation { goal::start_task(run, log, submission.text, totals, prompt, bound) }
        else if run.unattended || submission.resume { goal::ORDINARY }
        else { goal::prepare(run, log, submission.text, totals, prompt, bound) };
    if action == goal::FAILED { return; }
    if action == goal::EXECUTE {
        run.deferred_goal = run.unattended;
        run_bound(run, log, history, totals, bound, prompt, original);
        return;
    }
    if action == goal::CANCELLED || action == goal::REPLIED {
        let reason = if action == goal::CANCELLED { "cancelled" } else { "end_turn" };
        post(Event { kind: FINISHED, owner: run.owner, key: reason, data: "{\"modelCalls\":0,\"totalTokens\":0}", .. });
        return;
    }
    if run.publish_plan && trim(submission.text).len > 0 && !pre_analysis::publish(run, submission.text, totals) {
        if sync::cancel_token_is_canceled(run.cancel) {
            post(Event { kind: FINISHED, owner: run.owner, key: "cancelled", data: usage_payload(totals)[..], usage: totals, .. });
        } else { post(Event { kind: ERROR, owner: run.owner, data: "Unable to obtain a valid read-only plan.", usage: totals, .. }); }
        return;
    }
    var media = images::Batch { .. };
    if !submission.resume && (!images::stage(run.directory, submission.user, media) || !effects::begin(log, submission.text, media.references)) {
        post(Event { kind: ERROR, owner: run.owner, data: effects::UNAVAILABLE, .. });
        return;
    }
    if !run.unattended && !submission.resume && history.len != 0 { history.push(','); }
    if !run.unattended && !submission.resume { history.append(submission.user); }
    let checkpoint = if run.unattended { str(history[..], if history.len > 0 { "," } else { "" }, submission.user) } else { str(history[..]) };
    var detail: u8[>..] = [];
    var receipt = output::Receipt { requested: submission.output_schema.len > 0, .. };
    let stop = if run.unattended { unattended_run(run, log, history, submission.text, totals, detail) }
        else { run_model(run, log, history, totals, detail, receipt, if submission.resume { "" } else { original[..] }) };
    if run.unreconciled && stop != "cancelled" {
        let refusal = str("{\"kind\":\"tool_effect_unresolved\",\"recovery\":{\"reconcileMethod\":\"aster/session/reconcile_effects/v1\",\"unresolvedObligationIds\":", pending[..], "}}");
        post(Event { kind: ERROR, owner: run.owner, key: refusal[..], usage: totals, .. });
        return;
    }
    if stop == "error" {
        post(Event { kind: ERROR, owner: run.owner, data: detail[..], usage: totals, .. });
        return;
    }
    if stop == "cancelled" { history.clear(); history.append(checkpoint[..]); }
    if (stop == "end_turn" || stop == "duplicate_pause") && !seal_controls(run, log, history) {
        post(Event { kind: ERROR, owner: run.owner, data: effects::UNAVAILABLE, usage: totals, .. });
        return;
    }
    if !run.unattended { totals.verdict = verification::decide(run, log, stop); }
    if !run.unattended && stop != "duplicate_pause" && policy::may_complete(totals.verdict, stop == "cancelled") && !effects::complete(log, stop) {
        post(Event { kind: ERROR, owner: run.owner, data: effects::UNAVAILABLE, .. });
        return;
    }
    if !images::retire(history, run.workspace, run.directory) || !snapshot::persist(run, log, history, totals, original, stop) {
        post(Event { kind: ERROR, owner: run.owner, data: "Unable to commit session snapshot.", .. });
        return;
    }
    // The next prompt can be a context-free continuation. Persist the prompt
    // and settled tool observations before making the pause visible to the UI.
    if stop == "duplicate_pause" {
        post(Event { kind: ERROR, owner: run.owner, data: detail[..], usage: totals, .. });
        return;
    }
    if stop == "end_turn" && (totals.verdict == 3 || totals.verdict == 4) {
        let notice = verification::message(log, totals.verdict == 4);
        post(Event { kind: ERROR, owner: run.owner, data: notice[..], usage: totals, .. });
        return;
    }
    let retain = policy::retain_turn(run.memory.extract && run.memory_dir.len > 0, !run.unattended, stop == "end_turn", !submission.resume,
        trim(original[..]).len > 0 && trim(receipt.answer[..]).len > 0, sync::cancel_token_is_canceled(run.cancel));
    // ACP omits reasoning and per-model cost ledgers even when token counters are complete.
    let usage = usage_payload(totals);
    if stop == "end_turn" && sync::cancel_token_valid(submission.title_done) {
        sync::cancel_token_wait_done(submission.title_done, 500);
    }
    var extra: u8[>..] = [];
    output::metadata(submission.output_schema, receipt, stop, extra);
    let limit = if retain { run.memory.max_chars } else { 0 };
    observed(run, governance::POST_RESPONSE, "", receipt.answer, run.cancel, stop == "end_turn",
        totals.input, totals.output, totals.cached);
    post(Event { kind: FINISHED, owner: run.owner, key: stop, data: usage[..], usage: totals, metadata: extra[..],
        retention_related: if retain { run.recalled[..] } else { "" },
        retention_prompt: followup::prefix(original, limit), retention_answer: followup::prefix(receipt.answer, limit), .. });
}

thread_fn worker(run: Run, submission: Submission) {
    var current = run;
    var title = submission.title_done;
    defer { if sync::cancel_token_valid(title) { sync::cancel_token_release(title); } }
    if admitted(current) { run_turn(current, submission); }
    else { post(Event { kind: FINISHED, owner: current.owner, key: "cancelled", .. }); }
}

fn usage_payload(totals: const Usage&) -> u8[>..] {
    return str("{\"inputTokens\":", totals.input, ",\"outputTokens\":", totals.output, ",\"totalTokens\":", totals.input + totals.output, ",\"cachedReadTokens\":", totals.cached, ",\"cacheCreationTokens\":", totals.cache_written, ",\"modelCalls\":", totals.calls, ",\"costIsPartial\":true,\"numTurns\":", totals.calls, ",\"usageIsIncomplete\":true}");
}

struct BranchWork {
    started: i64,
    monotonic: i64,
    session: u8[..128],
    task: u8[..128],
    call: u8[],
    directory: u8[],
    spawn: u8[],
    prompt: u8[],
    verification: bool,
    steps: i64,
    schema: u8[],
    scoped: bool = false,
    permissions: u8[] = "",
    files: bool = false,
    prefix: u8[] = "",
    group: sync::CancelToken,
    gate: sync::AtomicI64,
}

// Runs without the parent's control or approval channels. A detached child
// can outlive that prompt. The dispatcher owns the final cancellation handle.
thread_fn child_worker(run: Run, work: BranchWork) {
    var child = children::Tracker { started: work.started, monotonic: work.monotonic,
        parent: run.session, session: work.session, task: work.task, .. };
    child.call.append(work.call);
    child.directory.append(work.directory);
    child.spawn.append(work.spawn);
    var prompt = str(work.prompt);
    if work.schema.len > 0 {
        format(prompt, "\nReturn a single JSON value matching this JSON Schema:\n", work.schema);
    }
    var totals = Usage { .. };
    var output: u8[>..] = [];
    let linked = sync::cancel_token_valid(work.group);
    let watcher = if linked { thread_spawn(follow_parent, work.group, run.cancel) } else { 0 };
    var ok = investigate(run, run.cancel, child, prompt, work.verification, totals, output, work.scoped, work.permissions, work.steps, true, work.files, work.prefix);
    if ok && work.schema.len > 0 {
        var structured: u8[>..] = [];
        ok = schema::extract(work.schema, output, structured);
        output.clear();
        if ok { output.append(structured[..]); }
        else { output.append("Child output did not conform to output_schema."); }
    }
    if linked && sync::cancel_token_is_canceled(work.group) { sync::cancel_token_cancel(run.cancel); }
    let committed = sync::atomic_i64_cas(work.gate, 0, 1);
    sync::cancel_token_mark_done(run.cancel);
    if linked { thread_wait(watcher); }
    let stopped = !committed || sync::cancel_token_is_canceled(run.cancel);
    if stopped { output.clear(); output.append("Child task cancelled"); }
    else if !ok && output.len == 0 { output.append("Child task did not complete"); }
    let status = if stopped { "stopped" } else if ok { "completed" } else { "error" };
    children::finish(run, child, status, output, true, totals);
}

// Only a direct call may consult the session's admitted wiki. Nested
// programs and limited workers cannot acquire an implicit read capability.
fn saved_notes(run: const agent::Run&, args: json::Node?, out: u8[>..]&) -> i64 {
    if (!run.host.wiki && !run.host.published) || run.search.id == 0 ||
        tools::denied(run, "search_wiki") || tools::denied(run, "read") || tools::denied(run, "open_local_asset") ||
        permissions::restricted(run.denies, "read") || permissions::restricted(run.denies, "search_wiki") ||
        permissions::restricted(run.denies, "open_local_asset") { return 0; }
    if !value::fields(args, " query engines limit timeout proxy format full_text_bytes ") { return 0; }
    let raw = trim(value::text(args, "query"));
    if raw.len == 0 || raw.len > 1024 || !wiki::valid_query(raw) { return 0; }
    let query = web::search_query(raw);
    if query.len == 0 { out.append("query must not be empty after URL sanitization"); return -1; }
    if breaker::claim_search(run.circuit, run.session, query) { return 0; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let body = str("{\"scope\":\"current\",\"query\":", value::quoted(query)[..], "}");
    let request, issue = json::parse(body, nodes, strings);
    if issue.len != 0 { out.append("Invalid local search"); return -1; }
    var result: u8[>..] = [];
    var call = model::Call { .. };
    call.name.append("search_wiki");
    format(call.id, "call_", store::unique()[..]);
    var diff: u8[>..] = [];
    tool_open(run, call, body);
    let allowed = preflight(run, governance::PRE_TOOL_USE, call.name, body, run.cancel, result);
    if allowed { executing(run, call); }
    let ok = allowed && !sync::cancel_token_is_canceled(run.cancel) &&
        host_search::invoke(run, request, false, result);
    tool_close(run, call, body, ok, -1, result, diff, "");
    if !allowed || sync::cancel_token_is_canceled(run.cancel) {
        out.append("Local knowledge lookup denied or cancelled.");
        return -1;
    }
    let decision = host_search::local_outcome(result, ok);
    if decision < 0 { out.append("local-knowledge: "); out.append(trim(result[..])); }
    if decision > 0 {
        breaker::remember_search(run.circuit, run.session, query);
        out.append(trim(result[..]));
        out.append("\n\nlocal-knowledge: saved notes matched this query, so the web was not searched. Call web_search again with the same query if these passages do not answer.");
    }
    return decision;
}
