import std;
import os;
import .tasks;
import .repeats;
import .workflow_runs;
import aster_core.recurring;
import json;
import aster_core;
import .protocol;
import .memory;

fn scoped(s: const Session&, params: json::Node?, schema: const u8[:]) -> bool {
    let operation = value::text(params, "operationId");
    let cwd = value::text(params, "cwd");
    var canonical: u8[>..] = [];
    return value::text(params, "schema") == schema && operation.len > 0 && operation.len <= 1024 && config::clean(operation) &&
        cwd.len > 0 && config::clean(cwd) && realpath(cwd, canonical) && canonical[..] == s.workspace[..];
}

fn session_info(s: const Session&, cat: const config::Catalog&) -> u8[>..] {
    let model = value::quoted(config::model_id(cat, s.model));
    let capacity = config::window(cat.models[s.model]);
    let percent = config::usage_percent(s.used, capacity);
    return str("{\"result\":{\"sessionId\":\"", s.id[..], "\",\"cwd\":", value::quoted(s.client_workspace)[..],
        ",\"permissionPosture\":\"", mode_id(s.mode), "\",\"model\":", model[..], ",\"resolvedModelId\":", model[..],
        ",\"modelFingerprint\":null,\"turns\":", s.turns, ",\"turnIndex\":", s.turns, ",\"context\":{\"used\":", s.used,
        ",\"total\":", capacity, ",\"breakdownAvailable\":false,\"usageAvailable\":", s.measured_context, ",\"usagePct\":", percent,
        ",\"turnCount\":", s.turns, ",\"freeTokens\":", max(0, capacity - s.used), "}}}");
}

fn delete_session(server: Server&, id: const u8[:], params: json::Node?, sid: const u8[:], index: i64, configured: const u8[:]) {
    var workspace: u8[>..] = [];
    let candidate = if index >= 0 && !json::member(params, "cwd") { server.sessions[index].workspace[..] } else { value::text(params, "cwd") };
    if candidate.len == 0 || !config::clean(candidate) || !realpath(candidate, workspace) || !is_dir(workspace) || workspace.len > 3800 { invalid(id, "Invalid workspace"); return; }
    if index >= 0 && (server.sessions[index].active || server.sessions[index].maintenance != 0 ||
            server.sessions[index].family.children.len > 0 || history_booking(server, sid) ||
            server.sessions[index].workspace[..] != workspace[..]) {
        invalid(id, "Session busy or outside requested workspace");
        return;
    }
    if !retirement::remove(workspace, sid, configured) { invalid(id, "Unknown session or snapshot did not match"); return; }
    if index >= 0 { release_session(server, index); }
    send_result(id, """{"success":true}""");
}

fn close_session(server: Server&, id: const u8[:], index: i64) {
    if index < 0 {
        send_result(id, """{"_meta":{"aster/closeOutcome":"notResident"}}""");
    } else if server.sessions[index].active || server.sessions[index].maintenance != 0 ||
              server.sessions[index].family.children.len > 0 {
        invalid(id, "Session is busy");
    } else {
        release_session(server, index);
        send_result(id, """{"_meta":{"aster/closeOutcome":"closed"}}""");
    }
}

fn release_session(server: Server&, index: i64) {
    let sid = str(server.sessions[index].id[..]);
    for ticket in server.extraction {
        if ticket.thread >= 0 && ticket.session[..] == sid { retention::cancel(ticket.gate, ticket.cancel); }
    }
    for entry, i in server.task_views { if entry.sid[..] == sid { server.task_views[i].sid.clear(); } }
    if server.side_owner == index { clear_side(server, -1); }
    var slot = server.repeats.len;
    while slot > 0 {
        slot--;
        if server.repeats[slot].owner == index { recurring::erase(server.repeats, slot); }
    }
    var pos = server.workflows.len;
    while pos > 0 {
        pos--;
        if server.workflows[pos].owner != index { continue; }
        if pos + 1 < server.workflows.len { server.workflows[pos] = server.workflows[server.workflows.len-1]; }
        server.workflows.pop();
    }
    server.sessions[index].id.clear();
    var at = server.receipts.len;
    while at > 0 {
        at--;
        if server.receipts[at].owner == index { server.receipts[at].owner = -1; }
    }
}

fn reply_local(s: Session&, id: const u8[:], text: const u8[:]) {
    s.local_success = true;
    text_update(s, "agent_message_chunk", text);
    let key = if !s.active && s.prompt_id.len > 0 { str("\"promptId\":", value::quoted(s.prompt_id)[..], ",") } else { str("") };
    send_result(id, str("{\"stopReason\":\"end_turn\",\"_meta\":{", key[..], "\"usage\":{\"inputTokens\":0,\"outputTokens\":0,\"totalTokens\":0,\"modelCalls\":0}}}"));
}

fn mcp_status_lines(statuses_json: const u8[:]) -> u8[>..] {
    var out = str("\n\nMCP servers:\n");
    var doc: json::Node[>..] = [];
    var raw: u8[>..] = [];
    let root, err = json::parse(statuses_json, doc, raw);
    guard root else {
        out.append("  (connector status unavailable)\n");
        return out;
    }
    if err.len != 0 || !value::is_array(root) {
        out.append("  (connector status unavailable)\n");
        return out;
    }
    if root.first == null { out.append("  (no MCP servers configured for this session)\n"); }
    json::each(root) { entry =>
        let name = value::text(entry, "name");
        let state = value::text(entry, "state");
        if state == "ready" {
            out.append(str("  - ", name, ": ready (", value::number(entry, "tool_count", 0), " tools)\n"));
        } else if state == "disabled" {
            out.append(str("  - ", name, ": disabled\n"));
        } else {
            out.append(str("  - ", name, ": unavailable [", value::text(entry, "reason_code"), "] ",
                value::text(entry, "detail"), " (retryable=", value::flag(entry, "retryable"), ")\n"));
        }
    }
    return out;
}

fn local_command(server: Server&, index: i64, cat: const config::Catalog&, id: const u8[:], text: const u8[:], remote: const u8[:]) -> bool {
    let s: Session& = server.sessions[index];
    let command, arg = commands::parts(text);
    if !commands::local(command) || command == "/goal" { return false; }
    if command == "/help" { reply_local(s, id, commands::help(s.session_loops, s.session_workflows, s.generation)); }
    else if command == "/tools" { reply_local(s, id, commands::listing(commands::tools_list(s.mode, remote, s.host), false)); }
    else if arg.len == 0 && (command == "/flush" || command == "/dream") {
        // Retention commits each extraction independently. Never acknowledge a
        // completed flush while this session still owns an extraction ticket.
        for slot in server.extraction {
            if slot.thread >= 0 && slot.session[..] == s.id[..] {
                reply_local(s, id, "Memory extraction is in progress. Check /tasks before trying again.");
                return true;
            }
        }
        if command == "/flush" { reply_local(s, id, "No pending memory writes."); }
        else { reply_local(s, id, "No pending memory observations to consolidate."); }
    }
    else if command == "/memory" {
        var out: u8[>..] = [];
        if memory_command(s, cat, arg, out) { reply_local(s, id, out); }
        else { invalid(id, out); }
    }
    else if command == "/workflow" && s.session_workflows {
        let answer = workflow_request(server, cat, index, arg);
        publish_workflows(server, index);
        reply_local(s, id, answer);
    }
    else if command == "/loop" && s.session_loops {
        let answer = repeat_request(server, index, arg);
        reply_local(s, id, answer);
    }
    else if command == "/tasks" {
        let verb, task = commands::parts(arg);
        if arg.len == 0 {
            let active = repeat_list(server, index);
            let tasks = taskview::listing(server.task_views, s.id);
            if active.len > 0 { reply_local(s, id, str("Scheduled loops\n", active[..], tasks[..])); }
            else { reply_local(s, id, tasks); }
        }
        else if verb != "stop" || task.len == 0 || task.len > 4096 { invalid(id, "Usage: /tasks [stop <task-id>]"); }
        else if cancel_repeat(server, index, task) || stop_job(server, index, task, true) { reply_local(s, id, "Task stopped."); }
        else { invalid(id, "task is not running, is not cancellable, or does not belong to this session"); }
    } else if command == "/compact" {
        // Clients run _aster/compact_conversation for the actual operation.
        // Dispatching the local command must not trigger a second model call.
        reply_local(s, id, str("Compacting context... (", s.messages, " messages, ",
            s.usage.input + s.usage.output, " tokens)"));
    } else if command == "/cost" {
        reply_local(s, id, contextview::cost(s.directory, s.id, followup::prefix(s.id, 8), config::model_id(cat, s.model), s.usage));
    } else if command == "/history" {
        reply_local(s, id, str("Messages: ", s.messages, "\nTokens:   ", s.usage.input + s.usage.output,
            "\nSession:  ", followup::prefix(s.id, 8)));
    } else if command == "/model" {
        if arg.len == 0 { reply_local(s, id, str("Current model: ", config::model_id(cat, s.model)[..])); }
        else if contains(arg, '/') {
            if !select_model(server, cat, index, id, arg, null) { return true; }
            reply_local(s, id, str("Current model: ", config::model_id(cat, s.model)[..]));
        }
        else { reply_local(s, id, "Usage: /model provider/model (e.g., /model anthropic/claude-sonnet-4-20250514)"); }
    } else if command == "/clear" {
        var journal = effects::Journal { .. };
        let problem = effects::open(journal, s.directory, s.id);
        defer effects::close(journal);
        if problem.len > 0 || effects::unresolved(journal)[..] != "[]" {
            failure(id, -32603, "Session is busy or has unresolved tool effects"); return true;
        }
        let plan = checklist::path(s.directory);
        if (stat_kind(plan, false) != 0 && !store::write_private(plan, "{}")) ||
           !store::save(s.directory, s.id, config::model_id(cat, s.model), "") {
            failure(id, -32603, "Failed to save history"); return true;
        }
        let cleared = s.messages;
        s.messages = 0;
        s.turns = 0;
        s.used = 0;
        s.measured_context = false;
        reply_local(s, id, str("Cleared ", cleared, " messages from model context. Saved chat history is retained."));
    } else if command == "/mcp" {
        var report = commands::listing(commands::tools_list(s.mode, remote, s.host), true);
        report.append(mcp_status_lines(mcp_meta_for(server, s))[..]);
        reply_local(s, id, report);
    }
    else { reply_local(s, id, str("Unknown command: ", command, "\nType /help for available commands.")); }
    return true;
}

fn token_usage(s: Session&, data: const u8[:], stop: const u8[:], evidence: const agent::Usage&) {
    var doc: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let usage, err = json::parse(data, doc, strings);
    if err.len != 0 || value::number(usage, "modelCalls") == 0 { return; }
    let input = value::number(usage, "inputTokens");
    let output = value::number(usage, "outputTokens");
    agent::accumulate(s.usage, evidence);
    let key = value::quoted(s.prompt_id);
    var meta = str("\"_meta\":{\"agentTimestampMs\":", time_ns() / 1000000, ",\"turnStartMs\":", s.start_ms, ",\"promptId\":", key[..]);
    if s.language.len > 0 { format(meta, ",\"outputLanguage\":", value::quoted(s.language)[..]); }
    meta.push('}');
    notify_for(s.connection, "_aster/session_notification", str("{\"sessionId\":\"", s.id[..], "\",\"update\":{\"sessionUpdate\":\"model_info\",\"inputTokens\":", input,
        ",\"outputTokens\":", output, ",\"totalTokens\":", input + output, ",\"sessionTotalTokens\":", s.usage.input + s.usage.output, "},", meta[..], "}"));
    let forced = effects::forced_stop(stop);
    if stop == "end_turn" || forced.len > 0 {
        let terminal = if evidence.verdict == 1 { "verified" } else if evidence.verdict == 2 { "unverified" } else { "narrative" };
        let status = if evidence.verdict == 1 { "passed" } else { "skipped" };
        let reason = if forced.len > 0 { str(",\"forced\":", value::quoted(forced)[..]) } else { str("") };
        notify_for(s.connection, "_aster/turn/outcome", str("{\"sessionId\":\"", s.id[..], "\",\"promptId\":", key[..],
            ",\"outcome\":{\"sessionUpdate\":\"turn_outcome\",\"terminal\":\"", terminal, "\",\"status\":\"", status,
            "\",\"requiredChecks\":", evidence.checks, ",\"failedChecks\":0", reason[..], "}}"));
    }
}

fn recover(s: Session&, id: const u8[:], method: const u8[:], params: json::Node?, entries: i64) {
    let reconcile = method == "_aster/session/reconcile_effects/v1";
    let _, valid = json::as_bool(json::member(params, "recoverRun"));
    if !memory::keys_valid(params, if reconcile { " sessionId recoverRun " } else { " sessionId " }) ||
        (!valid && json::member(params, "recoverRun")) { invalid(id, "Invalid session recovery request"); return; }
    if s.active {
        if !reconcile || value::flag(params, "recoverRun") { cancel_active(s); }
        if reconcile { invalid(id, "session_busy"); }
        else { send_result(id, str("{\"schema\":\"aster.acp.session-recover-run.v1\",\"sessionId\":\"", s.id[..], "\",\"recovered\":false}")); }
        return;
    }
    var log = effects::Journal { .. };
    let problem = effects::open(log, s.directory, s.id);
    defer effects::close(log);
    if problem.len > 0 { invalid(id, problem); return; }
    if !reconcile {
        send_result(id, str("{\"schema\":\"aster.acp.session-recover-run.v1\",\"sessionId\":\"", s.id[..], "\",\"recovered\":true}"));
        return;
    }
    let response = effects::reconcile(log, s.workspace, false, entries);
    if response.len == 0 { failure(id, -32603, "fact_store_unavailable"); return; }
    send_result(id, response);
}
