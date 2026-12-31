import std;
import .transport;
import .agent_profile;
import aster_web.circuit;
import os;
import json;
import sync;
import channel;
import aster_core;
import aster_http;
import aster_vec;
import aster_schema;
import .protocol;
import .observation;
import .request;
import .connections;
import .extensions;
import .queue;
import .prompt_status;
import .tasks;
import .history;
import .unattended;
import .suggestions;
import .btw;
import .maintenance;
import .retention;
import .resources;
import aster_core.definitions;

fn prompt(server: Server&, cat: const config::Catalog&, index: i64, id: const u8[:], params: json::Node?, line: const u8[:], invalidated: bool, queued: bool) {
    let s: Session& = server.sessions[index];
    let meta = json::member(params, "_meta");
    for name in ["generateTitle", "sendNow"] {
        let field = json::member(meta, name);
        let _, is_bool = json::as_bool(field);
        if field && !is_bool { invalid(id, str(name, " must be a boolean")); return; }
    }
    let prompt_id = value::text(meta, "promptId");
    if prompt_id.len > s.prompt_id.cap || id.len > s.request_id.cap { invalid(id, "Request identity is too long"); return; }
    let requested = posture(meta, s.mode);
    if requested < 0 { invalid(id, "Invalid permission posture"); return; }
    if requested == 3 && !server.unattended && !requirements_allow_yolo() {
        invalid(id, "YOLO permission posture is disabled by requirements"); return;
    }
    let timeout = timing(meta, "aster/confirmationTimeoutSecs", s.confirmation_sec);
    if timeout < 0 { invalid(id, "Invalid confirmation timeout"); return; }
    var text: u8[>..] = [];
    var user: u8[>..] = [];
    let resume_flag = json::member(meta, "aster/resumeInterruptedTurn");
    let resume, valid = json::as_bool(resume_flag);
    if resume_flag && !valid { invalid(id, "aster/resumeInterruptedTurn must be a boolean"); return; }
    if resume && (server.unattended || s.active || json::member(meta, "outputSchema")) {
        invalid(id, "Only an idle interactive session can resume an interrupted text turn.");
        return;
    }
    var directories: u8[>..] = [];
    let grants = json::member(meta, "aster/additionalDirectories");
    if grants && (server.unattended || s.source_review || resume || !tools::directory_grants(grants, directories)) {
        invalid(id, "Additional directories require an interactive turn and up to eight existing canonical directory paths");
        return;
    }
    let rule = json::member(meta, "outputSchema");
    var document: u8[>..] = [];
    if rule {
        if !value::is_object(rule) { invalid(id, "outputSchema must be a JSON Schema object"); return; }
        value::write(document, rule);
        if !schema::supported(document) {
            invalid(id, "Invalid or unsupported outputSchema");
            return;
        }
    }
    if !agent::convert_prompt(json::member(params, "prompt"), text, user, resume, document) {
        invalid(id, "Aster did not send this prompt. Supply text or a valid supported base64 image.");
        return;
    }
    let cmd, _ = commands::parts(text);
    if s.connectors >= 0 && server.groups[s.connectors].thread != 0 {
        invalid(id, "MCP discovery is in progress");
        return;
    }
    if rule && (server.unattended || commands::local(cmd)) {
        invalid(id, "outputSchema is supported only for ordinary model turns");
        return;
    }
    if s.active && cmd == "/tasks" && local_command(server, index, cat, id, text, "") { return; }
    if s.active {
        if !enqueue(server, index, prompt_id, text, line, value::flag(meta, "sendNow")) {
            invalid(id, "Session prompt queue is full");
            return;
        }
        approvals::interaction(s.approval_circuit, !queued && !resume && !commands::local(cmd));
        if value::flag(meta, "sendNow") { cancel_active(s); }
        return;
    }
    let forgotten = prompt_id.len > 0 && forget_prompt(server, index, prompt_id);
    if forgotten || invalidated {
        remember(server, index, prompt_id, "cancelled");
        if prompt_id.len == 0 { send_result(id, """{"stopReason":"cancelled"}"""); }
        else { send_result(id, str("{\"stopReason\":\"cancelled\",\"_meta\":{\"promptId\":", value::quoted(prompt_id)[..], "}}")); }
        return;
    }
    s.mode = if s.source_review { 1 } else { requested };
    s.host.computer = policy::desktop_capability(server.client.computer, server.client.per_turn, value::flag(meta, "aster/computerUse"),
        !server.unattended && !resume, s.source_review);
    s.host.local_approval = server.client.local_approval && s.host.computer;
    s.epoch++;
    s.reply_title.clear();
    s.last_request.clear();
    s.last_answer.clear();
    if server.client.terminal_markdown && !server.unattended && !resume && !json::member(meta, "outputSchema") && !starts_with(cmd, "/") {
        s.last_request.append(followup::prefix(text, 4000));
    }
    let remote = offers(server, s);
    s.local_success = false;
    s.prompt_id.clear();
    s.prompt_id.append(prompt_id);
    if cmd == "/mcp" && s.connectors >= 0 && server.groups[s.connectors].degraded &&
        server.opening < 8 && server.remote.len <= 67108864 {
        refresh_peers(server, s, id);
        return;
    }
    if s.generation && !resume && (cmd == "/imagine" || cmd == "/imagine-video") {
        let _, arg = commands::parts(text);
        if arg.len == 0 || arg.len > 4096 {
            reply_local(s, id, str("Usage: ", cmd, " <description>"));
            remember(server, index, prompt_id, "end_turn");
            s.prompt_id.clear();
            return;
        }
        launch_job(server, cat, index, id, prompt_id, text, user, timeout, 0, 0, false, false, "", false, true);
        return;
    }
    if local_command(server, index, cat, id, text, remote) {
        if s.local_success { remember(server, index, prompt_id, "end_turn"); }
        else { remember(server, index, prompt_id, "error", "Invalid params"); }
        s.prompt_id.clear();
        return;
    }
    approvals::interaction(s.approval_circuit, !queued && !resume);
    let explicit = value::flag(meta, "generateTitle") && !json::member(meta, "outputSchema");
    s.boundary_seq = if value::flag(meta, "aster/turnBoundary") { transcript::current_seq(s.directory, s.id) } else { -1 };
    launch_job(server, cat, index, id, prompt_id, text, user, timeout, 0, 0, resume, explicit, document,
        observation_requested(meta, prompt_id), false, directories[..]);
}

fn launch_job(server: Server&, cat: const config::Catalog&, index: i64, id: const u8[:], prompt_id: const u8[:], text: const u8[:], user: const u8[:], timeout: i64, compact: i64, snapshot: i64, resume: bool = false, explicit_title: bool = false, schema_json: const u8[:] = "", observe: bool = false, media: bool = false, directories: const u8[:] = "") {
    let s: Session& = server.sessions[index];
    // Freeze profiles for the entire turn. The child must use the definition
    // the model was offered, even if its file changes while the model runs.
    var profiles: workers::Spec[>..] = [];
    workers::remove(server.worker_definitions, index);
    s.host.worker_names.clear();
    if s.use_definitions && compact == 0 && !permissions::matches(s.denies, "task", true) {
        let home = store::product_home();
        definitions::catalog(home, true, s.workspace, s.denies, profiles);
        definitions::catalog(home, false, s.workspace, s.denies, profiles);
        for profile in profiles {
            if tools::listed(s.host.selection.workers, profile.name) { continue; }
            server.worker_definitions.push(workers::Registration { owner: index, worker: profile });
            format(s.host.worker_names, ",\"", profile.name[..], "\"");
        }
    }
    let remote = offers(server, s);
    s.cancel = sync::cancel_token_new();
    s.replies = channel::open_bytes(4, 67108864);
    if compact == 0 && !server.unattended { s.controls = channel::open_bytes(16, 135169); }
    s.active = true;
    s.discard_grants = false;
    s.prompt_active = compact == 0;
    server.running++;
    s.request_id.clear();
    s.request_id.append(id);
    s.observation = Observation { .. };
    s.prompt_id.clear();
    s.prompt_id.append(prompt_id);
    s.start_ms = time_ns() / 1000000;
    s.started = clock_ns();
    if server.unattended {
        s.done = sync::cancel_token_new();
        s.expired = sync::cancel_token_new();
        s.watchdog = thread_spawn(deadline, s.cancel, s.done, s.expired, server.budget_ms);
    }
    let inferred = agent::language(text);
    if inferred.len > 0 && !resume && compact == 0 {
        s.language.clear();
        s.language.append(inferred);
    }
    if compact == 0 {
        queue_changed(server, index, true, text);
        text_update(s, "agent_thought_chunk", "");
    }
    var selected = cat.models[s.model];
    selected.context = config::window(cat.models[s.model]);
    var peers: connector::Declaration[>..] = [];
    connections(server, s, peers);
    if s.circuit.id == 0 { s.circuit = breaker::create(cat.headless.max_failures, cat.headless.suspend_ms); }
    var run = agent::Run {
        observe: observe,
        publish_plan: s.mode == 1 && !s.source_review && !resume && !server.unattended && compact == 0,
        owner: index, session: s.id, workspace: s.workspace, client_workspace: s.client_workspace, additional_directories: directories, root: s.state,
        directory: s.directory, model: selected, provider: cat.providers[selected.provider],
        role: s.role, mode: s.mode, cancel: s.cancel, replies: s.replies, controls: s.controls, confirmation_sec: timeout, track_approvals: true,
        client_read: server.client.read_files && s.documents, client_write: server.client.write_files && s.documents,
        prior_tokens: s.usage.input + s.usage.output,
        sessions_dir: cat.sessions_dir, started_ms: s.start_ms, unattended: server.unattended,
        terminal: s.last_request.len > 0, english_ui: server.client.english_ui, reply_language: s.language,
        max_turns: server.max_turns,
        observation_entries: cat.observation_entries,
        max_tool_rounds: if server.unattended { 0 } else { cat.max_tool_rounds },
        continuation: server.unattended && server.continuation, engineering: s.engineering, session_grants: s.grants,
        effort: s.effort,
        search: if s.source_review { channel::Channel<agent::SearchJob> { id: 0 } } else { server.search },
        host: s.host, wiki_root: s.wiki_root, plugins: server.plugins, surfaces: server.surfaces[..],
        remote: remote, suites: cat.suites[..], connectors: peers[..],
        skill_dirs: cat.skill_dirs[..], local_skills: cat.local_skills[..],
        memory_dir: if server.unattended || s.source_review { "" } else { memory::directory(cat.memory_dir, s.workspace)[..] },
        memory: cat.memory, headless: cat.headless, circuit: s.circuit, denies: s.denies, allows: s.allows,
        governance: copy(server.governance), profiles: profiles[..],
    };
    run.mcp_summary.append(mcp_summary_for(server, s));
    run.session_rules.append(s.session_rules);
    let title = if !resume && !server.unattended && compact == 0 && (explicit_title || s.last_request.len > 0) {
        start_title(server, run, text, explicit_title)
    } else { sync::cancel_token_none() };
    let job = agent::Submission { prompt_id: prompt_id, text: text, user: user, compact: compact, snapshot: snapshot, resume: resume, output_schema: schema_json, title_done: title };
    server.starts.push(Launch { run: copy(run), job: copy(job), media: media });
}

fn client_response(server: Server&, root: json::Node?, line: const u8[:]) {
    let key = value::text(root, "id");
    if key.len == 0 { return; }
    for s, i in server.sessions {
        if s.active && s.pending[..] == key && !sync::cancel_token_is_canceled(s.cancel) {
            channel::try_send(s.replies, line);
            server.sessions[i].pending.clear();
            return;
        }
    }
}

fn select_model(server: Server&, cat: const config::Catalog&, index: i64, id: const u8[:],
                model_id: const u8[:], meta: json::Node?) -> bool {
    let s: Session& = server.sessions[index];
    let selected = config::lookup(cat, model_id);
    if selected < 0 { invalid(id, str("unknown model id: ", model_id)); return false; }
    let issue = config::window_error(cat.models[selected]);
    if issue.len > 0 { failure(id, -32603, "Internal error", issue); return false; }
    let err = config::switch_effort(s.effort, meta, cat.models[selected].control, model_id);
    if err.len > 0 { invalid(id, err); return false; }
    s.model = selected;
    server.switched_model = selected;
    server.effort = s.effort;
    server.catalog_owner = index;
    server.client.refresh = true;
    notify_for(s.connection, "_aster/session/tooling/update", commands::tooling(s.id, s.mode, "", offers(server, s), s.host));
    if !server.client.model_discovery { notify_for(s.connection, "_aster/models/update", config::state(cat, selected, s.effort)); }
    return true;
}

fn session_method(server: Server&, cat: const config::Catalog&, index: i64, id: const u8[:], method: const u8[:], params: json::Node?) {
    let s: Session& = server.sessions[index];
    if method == "session/set_mode" || method == "_aster/permission_posture" {
        let extension = method == "_aster/permission_posture";
        let name = if extension && !json::member(params, "posture") { "default" }
            else { value::text(params, if extension { "posture" } else { "modeId" }) };
        let mode = mode_code(name);
        if wire::enabled && !extension && mode < 0 { send_result(id, "{}"); return; }
        if mode < 0 { invalid(id, str("unknown permission posture ", value::quoted(name)[..], "; expected one of: default, plan, auto, yolo")); return; }
        if mode == 3 && !server.unattended && !requirements_allow_yolo() {
            invalid(id, "YOLO permission posture is disabled by requirements"); return;
        }
        // A worker keeps the copy admitted at launch. Changes here affect
        // only subsequent turns, including a prompt waiting in the FIFO.
        if s.source_review { invalid(id, "Cannot replace this session's permission policy"); return; }
        var rules = str(s.denies[..]);
        if extension && (!permissions::extend(rules, params) || rules.len > s.denies.cap) {
            invalid(id, "deny must contain nonempty strings"); return;
        }
        s.denies.clear();
        s.denies.append(rules[..]);
        s.mode = mode;
        if mode == 1 {
            s.grants = 0;
            s.session_rules.clear();
            s.discard_grants = s.active;
        }
        notify_for(s.connection, "_aster/session/tooling/update", commands::tooling(s.id, s.mode, "", offers(server, s), s.host));
        update(s, str("{\"sessionUpdate\":\"current_mode_update\",\"currentModeId\":\"", mode_id(mode), "\"}"));
        if extension { send_result(id, str("{\"result\":{\"sessionId\":\"", s.id[..], "\",\"permissionPosture\":\"", mode_id(mode), "\"}}")); }
        else { send_result(id, "{}"); }
        return;
    }
    if method == "session/set_model" || method == "session/set_config_option" {
        let option = method == "session/set_config_option";
        if option && value::text(params, "configId") != "model" {
            invalid(id, str("unknown config option: ", value::text(params, "configId"), " (expected model)")); return;
        }
        let _, ok = json::as_string(json::member(params, "value"));
        if option && !ok { invalid(id, "model config option takes a model id"); return; }
        let model_id = value::text(params, if option { "value" } else { "modelId" });
        if !select_model(server, cat, index, id, model_id, json::member(params, "_meta")) { return; }
        if option { send_result(id, str("{\"configOptions\":", config_options(cat, s.model)[..], "}")); }
        else {
            let token = if s.effort.len == 0 { "default" } else { s.effort[..] };
            send_result(id, str("{\"_meta\":{\"reasoningEffort\":", value::quoted(token)[..], "}}"));
        }
        return;
    }
    if method == "_aster/session/confirmation_timeout" {
        let secs = timing(params, "timeoutSecs", -1);
        if secs < 0 { invalid(id, "Invalid confirmation timeout"); return; }
        s.confirmation_sec = secs;
        let literal = if secs == 0 { str("null") } else { str(secs) };
        send_result(id, str("{\"result\":{\"sessionId\":\"", s.id[..], "\",\"timeoutSecs\":", literal[..], ",\"neverExpires\":", secs == 0, "}}"));
        return;
    }
    failure(id, -32601, "Method not found");
}

fn dispatch(server: Server&, cat: const config::Catalog&, line: const u8[:], invalidated: bool = false) {
    var scratch = memory::View { .. };
    var collection = avec::Collection { .. };
    dispatch_with(server, cat, line, scratch, collection, invalidated, true);
}

fn valid_envelope(root: json::Node?) -> bool {
    guard root else { return false; }
    if !value::is_object(root) { return false; }
    var seen: bool[6] = [false; 6];
    var field = root.first;
    while field {
        for name, index in ["id", "method", "params", "result", "error", "jsonrpc"] {
            if field.key != name { continue; }
            if seen[index] { return false; }
            seen[index] = true;
        }
        field .= field.next;
    }
    if seen[1] { return !seen[3] && !seen[4]; }
    return seen[0] && seen[3] != seen[4];
}

fn absent(node: json::Node?) -> bool {
    guard node else { return true; }
    match node.val {
        Null => { return true; },
        _ => { return false; },
    }
}

fn dispatch_with(server: Server&, cat: const config::Catalog&, line: const u8[:], view: memory::View&, collection: avec::Collection&, invalidated: bool = false, queued: bool = false) {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(line, nodes, decoded);
    if err.len > 0 || !tools::valid_text(line) { failure("null", -32700, "Parse error"); return; }
    if !valid_envelope(root) || value::text(root, "jsonrpc") != "2.0" { failure("null", -32600, "Invalid Request"); return; }
    if !json::member(root, "method") && (json::member(root, "result") || json::member(root, "error")) {
        client_response(server, root, line);
        return;
    }
    let method = value::text(root, "method");
    if method.len == 0 { failure("null", -32600, "Invalid Request"); return; }
    let params = json::member(root, "params");
    let sid = if json::member(params, "sessionId") { value::text(params, "sessionId") } else { value::text(params, "session_id") };
    let index = find_session(server, sid);
    let key = json::member(root, "id");
    if method == "session/cancel" && !key {
        if index >= 0 {
            let session: Session& = server.sessions[index];
            let meta = json::member(params, "_meta");
            let pinned = value::text(meta, "promptId");
            if json::member(meta, "promptId") && (pinned.len == 0 || pinned.len > 4096) {
                return;
            }
            if pinned.len == 0 { invalidate_urgent(server, index); }
            if policy::cancel_matches(session.active, session.id[..] == sid, pinned.len > 0, pinned == session.prompt_id[..]) {
                let rewind, valid = json::as_bool(json::member(meta, "rewindIfNoOutput"));
                if valid && rewind && server.side_owner == index { clear_side(server, index); }
                cancel_active(session);
            }
            else if pinned.len > 0 { remember(server, index, pinned, ""); }
        }
        return;
    }
    guard key else { return; }
    let _, numeric = json::as_i64(key);
    let _, string_id = json::as_string(key);
    if !numeric && !string_id { failure("null", -32600, "Invalid Request"); return; }
    let id = wire::request_id(value::encode(key));
    if method == "initialize" { initialize(server, cat, id, params); return; }
    if !server.client.initialized { failure(id, -32002, "Not initialized"); return; }
    var invalid_field: u8[>..] = [];
    if !request::validate(root, line, method, params, invalid_field) { invalid(id, invalid_field); return; }
    if wire::enabled && method == "authenticate" {
        let name = value::text(params, "methodId");
        if name == "aster.api_key" {
            if shellrpc::profile.api { send_result(id, "{}"); }
            else { failure(id, -32000, "Authentication required", "Set ASTER_API_KEY or add api_key/env_key to config.toml."); }
        } else if name == "aster" {
            if shellrpc::profile.login { send_result(id, "{}"); }
            else { failure(id, -32000, "Authentication required"); }
        } else { invalid(id, str("unsupported auth method: ", name)); }
        return;
    }
    if method == "authenticate" {
        // Aster advertises no interactive authentication methods. Like
        // the Rust agent, acknowledge the request without altering the ACL.
        let meta = json::member(params, "_meta");
        if !absent(meta) && !value::is_object(meta) { invalid(id, "Invalid authentication request"); }
        else { send_result(id, "{}"); }
        return;
    }
    if method == "session/fork" || (!wire::enabled && method == "session/resume") {
        let mcp = json::member(params, "mcpServers");
        if mcp && !value::is_array(mcp) { invalid(id, "Invalid session request"); }
        else { failure(id, -32601, "Method not found"); }
        return;
    }
    if starts_with(method, "_") && absent(params) { failure(id, -32602, "Invalid params"); return; }
    if method == "_aster/health" { send_result(id, """{"ok":true}"""); return; }
    let registry_prefix = "_aster/git/worktree/";
    if starts_with(method, registry_prefix) { worktrees(server, id, method[registry_prefix.len..], params); return; }
    if starts_with(method, "_aster/interject") {
        let correction = trim(value::text(params, "text"));
        if sid.len == 0 { invalid(id, "interject request: sessionId"); return; }
        if correction.len == 0 || id.len > 4096 { invalid(id, "interject request: text"); return; }
        if index < 0 { invalid(id, "unknown session id"); return; }
        let session: Session& = server.sessions[index];
        if !session.active || session.controls.id == 0 || sync::cancel_token_is_canceled(session.cancel) {
            failure(id, -32603, "Internal error", "Run control error: there is no active run to control");
        } else if correction.len > 131072 {
            failure(id, -32603, "Internal error", "Run control error: steer input exceeds 131072 bytes");
        } else if channel::try_send(session.controls, str(id[..], "\n", correction)) != 1 {
            failure(id, -32603, "Internal error", "Run control queue full");
        }
        return;
    }
    if method == "_aster/btw" || method == "_aster/btw/cancel" {
        side_request(server, cat, id, index, params, method == "_aster/btw/cancel");
        return;
    }
    if method == "_aster/followup/generate" || method == "_aster/suggestPrompt" {
        start_suggestion(server, cat, id, index, params, method == "_aster/suggestPrompt");
        return;
    }
    if history_booking(server, sid) && method != "_aster/session/prompt_status/v1" && method != "_aster/session/info" {
        invalid(id, "Session prefix fork in progress");
        return;
    }
    let reviewing = method == "_aster/review/target" || method == "_aster/review/admit" || method == "_aster/review/settle";
    let goal_change = starts_with(method, "_aster/goal/") && method != "_aster/goal/state" && method != "_aster/goal/import/preview";
    if index >= 0 && ((server.sessions[index].active && (reviewing || goal_change)) ||
        (server.sessions[index].maintenance != 0 && (reviewing || goal_change || method == "session/prompt" ||
        method == "session/load" || method == "_aster/session/delete" || starts_with(method, "_aster/compact_conversation") ||
        method == "_aster/session/fork/prefix/v1"))) {
        if !enqueue(server, index, "", "", line) { invalid(id, "Session queue is full"); }
        return;
    }
    if reviewing { maintenance(server, cat, index, id, method, params); return; }
    if method == "_aster/session/fork/prefix/v1" { history_request(server, cat, index, id, params, true); return; }
    if method == "session/new" || method == "session/load" || (wire::enabled && method == "session/resume") {
        open_session(server, cat, id, params, method != "session/new");
        return;
    }
    if starts_with(method, "_aster/compact_conversation") {
        if sid.len == 0 { invalid(id, "compact request: sessionId"); return; }
        if index < 0 { invalid(id, "unknown session id"); return; }
        if server.sessions[index].active || server.unattended || id.len > 4096 {
            invalid(id, "Manual compaction needs an idle interactive session"); return;
        }
        let mode = value::text(params, "mode");
        let max_size = timing(params, "snapshotMaxBytes", timing(params, "snapshot_max_bytes", 0));
        let supplied = json::member(params, "snapshotMaxBytes") || json::member(params, "snapshot_max_bytes");
        if (mode.len > 0 && mode != "deterministic_snapshot" && mode != "llm") ||
           (supplied && (max_size < 256 || max_size > 32768 || mode == "llm")) {
            invalid(id, "Invalid compact mode or snapshotMaxBytes"); return;
        }
        let focus = value::text(params, if json::member(params, "userContext") { "userContext" } else { "user_context" });
        if focus.len > 16384 { invalid(id, "Compaction focus is too large"); return; }
        let budget = if mode == "deterministic_snapshot" { if supplied { max_size } else { 2048 } } else { 0 };
        launch_job(server, cat, index, id, "", str(focus), "", 0, 1, budget);
        return;
    }
    if method == "_aster/goal/state" || method == "_aster/goal/definition" || method == "_aster/goal/plan" || method == "_aster/goal/control" ||
       method == "_aster/goal/import" || method == "_aster/goal/import/preview" || method == "_aster/goal/wait" {
        let owner = find_session(server, value::text(params, "session_id"));
        if owner < 0 { failure(id, -32002, "Resource not found"); return; }
        let session: Session& = server.sessions[owner];
        var out: u8[>..] = [];
        if method == "_aster/goal/state" {
            if !goal::state(session.directory, session.id, session.workspace, out, session.engineering) { failure(id, -32603, "Unreadable goal record"); return; }
        } else if method == "_aster/goal/import/preview" {
            if !goal::preview_import(session.directory, session.id, session.workspace, params, session.engineering, out) {
                invalid(id, "goal.conflict: cannot select a matching legacy source");
                return;
            }
        } else {
            if session.active || !goal::mutate(session.directory, session.id, session.workspace, params, method, session.engineering, out) {
                invalid(id, "Invalid or stale goal operation");
                return;
            }
        }
        send_result(id, out);
        return;
    }
    if method == "_aster/memory/manage" || method == "_aster/memory/snapshot" ||
        method == "_aster/memory/flush" || method == "_aster/memory/dream" {
        memory_rpc(server, cat, id, params, method, line.len, view, collection);
        return;
    }
    if method == "_aster/wiki/search" {
        let root = value::text(params, "wiki");
        let q = value::text(params, "query");
        let admit, ok = json::as_bool(json::member(params, "admit"));
        if !wiki::valid_query(q) || root.len == 0 || root.len > 8192 || (!ok && json::member(params, "admit")) {
            invalid(id, "invalid Wiki search");
            return;
        }
        send_result(id, wiki::published(server.wikis, root, "", q, admit));
        return;
    }
    if method == "_aster/workspace/search/v1" {
        if index < 0 { invalid(id, "unknown session id"); return; }
        let s: Session& = server.sessions[index];
        let q = value::text(params, "query");
        if value::text(params, "schema") != retrieval::SCHEMA || !retrieval::valid_query(q) || id.len > 4096 {
            invalid(id, "invalid workspace search query");
            return;
        }
        if !scoped(s, params, retrieval::SCHEMA) { failure(id, -32002, "Workspace mismatch"); return; }
        if s.source_review || permissions::matches(s.denies, "read", true) || permissions::matches(s.denies, "search", true) || server.search.id == 0 { invalid(id, "Permission denied for workspace search"); return; }
        var request = agent::SearchJob { queued: clock_ns(), workspace: s.workspace, session: s.id, .. };
        request.key.append(id[..]);
        request.query.append(q);
        request.operation.append(value::text(params, "operationId"));
        if channel::try_send(server.search, request) != 1 { failure(id, -32603, "Workspace index busy"); return; }
        server.searching++;
        return;
    }
    if method == "_aster/session/list" || (wire::enabled && method == "session/list") {
        var request = inventory::Query { shell: method == "session/list", .. };
        if value::encode(params).len > 1048576 || (!request.shell && !inventory::parse(params, request)) {
            invalid(id, "invalid session list request");
            return;
        }
        if server.catalog_thread != 0 { invalid(id, "session catalog query already in progress"); return; }
        let requested = value::text(params, "cwd");
        var canonical: u8[>..] = [];
        if !realpath(if requested.len > 0 { requested } else { server.workspace[..] }, canonical) ||
           canonical[..] != server.workspace[..] || !is_dir(canonical) ||
           (server.plugins.handle != 0 && !plugin::workspace_ok(server.plugins, canonical)) {
            failure(id, -32002, "Resource not found");
            return;
        }
        server.catalog_thread = thread_spawn(inventory::lookup, id[..], server.workspace[..], server.state[..], request);
        return;
    }
    if method == "_aster/session/delete" { delete_session(server, id, params, sid, index, cat.sessions_dir); return; }
    if method == "_aster/session/background-tasks/v1" || method == "_aster/session/background-tasks/stop/v1" || method == "_aster/subagent/cancel" {
        tasks_request(server, index, id, method, params);
        return;
    }
    if method == "_aster/session/prompt_status/v1" { prompt_status(server, index, id, params); return; }
    if method == "_aster/session/resources/v1" { resources(server, cat, index, id, params); return; }
    if method == "_aster/session/info" {
        if sid.len == 0 { invalid(id, "session info request: sessionId"); return; }
        if index < 0 { send_result(id, "{\"result\":null}"); return; }
        send_result(id, session_info(server.sessions[index], cat));
        return;
    }
    if method == "_aster/session/tooling/v1" || method == "_aster/session/transcript/page/v1" {
        if index < 0 { invalid(id, "unknown session id"); return; }
        let s: Session& = server.sessions[index];
        let tooling = method == "_aster/session/tooling/v1";
        if !scoped(s, params, if tooling { commands::TOOLING } else { commands::TRANSCRIPT }) { invalid(id, "Invalid session request"); return; }
        if tooling { send_result(id, commands::tooling(s.id, s.mode, value::text(params, "operationId"), offers(server, s), s.host)); }
        else { history_request(server, cat, index, id, params, false); }
        return;
    }
    if method == "_aster/session/reconcile_effects/v1" || method == "_aster/session/recover_run/v1" {
        if index < 0 { invalid(id, "Unknown session"); return; }
        recover(server.sessions[index], id, method, params, cat.observation_entries);
        return;
    }
    if method == "_aster/models/list" {
        let model = if server.switched_model >= 0 { server.switched_model } else { cat.current };
        send_result(id, str("{\"error\":null,\"result\":", config::state(cat, model, server.effort)[..], "}"));
        return;
    }
    if wire::enabled && method == "session/close" {
        if sid.len == 0 { invalid(id, "sessionId"); return; }
        close_session(server, id, index);
        return;
    }
    if method != "session/prompt" && method != "session/set_mode" && method != "session/set_model" && method != "session/set_config_option" && method != "_aster/permission_posture" && method != "_aster/session/confirmation_timeout" {
        failure(id, -32601, "Method not found", if starts_with(method, "_") { method[1..] } else { "" });
        return;
    }
    if index < 0 { invalid(id, "Unknown session"); return; }
    if method == "session/prompt" { prompt(server, cat, index, id, params, line, invalidated, queued); return; }
    session_method(server, cat, index, id, method, params);
}

fn worker_event(server: Server&, cat: const config::Catalog&, event: const agent::Event&) {
    if event.owner < 0 || event.owner >= server.sessions.len { return; }
    if event.kind == agent::TASK_START { start_child(server, cat, event); return; }
    if event.kind == agent::TASK_CONTROL { control_child(server, event); return; }
    if event.kind == agent::TASK_FINISHED || event.kind == agent::CHILD_PROGRESS || event.kind == agent::CHILD_TOOL {
        child_event(server, event, cat);
        return;
    }
    let s: Session& = server.sessions[event.owner];
    if event.kind == agent::HOST_RESULT {
        thread_wait(s.maintenance);
        s.maintenance = 0;
        server.running--;
        if event.data.len > 0 { send_result(event.key, event.data); }
        else { invalid(event.key, "Invalid or stale review request"); }
        promote(server, cat, event.owner);
        return;
    }
    if !s.active { return; }
    if event.kind == agent::RUN_OPENED || event.kind == agent::MODEL_OPENED || event.kind == agent::MODEL_CLOSED {
        observe_step(s, event);
        return;
    }
    if event.kind == agent::TURN_COUNT {
        s.turns = event.turns;
        return;
    }
    if event.kind == agent::MESSAGE_COUNT {
        s.messages = event.messages;
        return;
    }
    if event.kind == agent::STEER_RESULT {
        approvals::interaction(s.approval_circuit, event.data.len == 0);
        if event.data.len > 0 { failure(event.key, -32603, "Internal error", event.data); }
        else { send_result(event.key, """{"ok":true}"""); }
        return;
    }
    if event.kind == agent::FINAL_ANSWER {
        s.last_answer.clear();
        if event.data.len <= s.last_answer.cap { s.last_answer.append(event.data); }
        return;
    }
    if event.kind == agent::GOAL_ACTIVITY {
        notify_for(s.connection, "_aster/goal/setup_activity", str("{\"sessionId\":\"", s.id[..], "\",\"stage\":", event.data, "}"));
        return;
    }
    if event.kind == agent::JOB_START { start_shell(server, event); return; }
    if event.kind == agent::JOB_END || event.kind == agent::CHILD_START || event.kind == agent::CHILD_END || event.kind == agent::NOTICE {
        taskview::observe(server.task_views, s.id, event.data);
    }
    if event.kind == agent::JOB_END {
        update(s, event.data, "", true);
        taskhost::finish_shell(s.family, event.key);
        return;
    }
    if event.kind == agent::NOTICE {
        update(s, event.data, "", true);
        return;
    }
    if event.kind == agent::SCOPE_TREE_UPDATED {
        notify_for(s.connection, "_aster/session/scope_tree/update", str("{\"sessionId\":", value::quoted(s.id)[..], ",\"scopeTree\":", event.data, "}"));
        return;
    }
    if event.kind == agent::APPROVAL_EXPIRED {
        if s.pending[..] == event.key { s.pending.clear(); }
        approvals::expired(s.approval_circuit);
        return;
    }
    if event.kind == agent::APPROVAL_ANSWERED {
        approvals::interaction(s.approval_circuit, true);
        return;
    }
    if event.kind == agent::REQUEST {
        if !sync::cancel_token_is_canceled(s.cancel) {
            if event.approval && !approvals::can_ask(s.approval_circuit) {
                let denial = str("{\"id\":", value::quoted(event.key)[..],
                    ""","result":{"outcome":{"outcome":"selected","optionId":"reject-circuit"}}}""");
                if channel::try_send(s.replies, denial) != 1 { cancel_active(s); }
                return;
            }
            s.pending.clear();
            s.pending.append(event.key);
            // Permission requests are emitted after the request boundary. Keep
            // them on the session's owning WebSocket generation instead of
            // falling back to whichever connection became newest.
            wire::emit_for(s.connection, event.data);
        }
        return;
    }
    if event.kind == agent::TEXT || event.kind == agent::THOUGHT {
        if !sync::cancel_token_is_canceled(s.cancel) {
            text_update(s, if event.kind == agent::TEXT { "agent_message_chunk" } else { "agent_thought_chunk" }, event.data);
        }
        return;
    }
    taskhost::observe(s.family, s.cancel, event);
    if event.kind == agent::CHILD_START || event.kind == agent::CHILD_END || event.kind == agent::UPDATE {
        if event.kind == agent::UPDATE {
            // Context is the latest measured prompt. Aggregate input/output
            // across all calls separately for turn and session usage.
            if event.usage.calls > 0 {
                s.used = event.usage.input;
                s.measured_context = true;
            }
            update(s, event.data, event.key);
        }
        else { update(s, event.data, "", true); }
        return;
    }
    if event.kind != agent::FINISHED && event.kind != agent::ERROR { return; }
    thread_wait(s.thread);
    close_observation(s, event);
    if s.controls.id != 0 {
        channel::close(s.controls);
        loop {
            var pending: u8[>..] = [];
            if channel::try_recv(s.controls, pending) != 1 { break; }
            let key, _, _ = split_once(pending[..], '\n');
            failure(key, -32603, "Internal error", "Run control error: there is no active run to control");
        }
        channel::release(s.controls);
        s.controls = channel::ByteChannel { id: 0 };
    }
    if s.prompt_active && (event.kind != agent::FINISHED || event.key != "end_turn") {
        for job in server.suggestions {
            if job.thread != 0 && job.is_title && job.explicit && job.owner == event.owner && job.epoch == s.epoch {
                sync::cancel_token_cancel(job.cancel);
            }
        }
        s.last_request.clear();
        s.last_answer.clear();
    }
    if !s.discard_grants {
        s.grants = s.grants | event.usage.grants;
        for rule in split(event.usage.new_session_rules, '\n') {
            if rule.len == 0 || s.session_rules.len + rule.len + 1 > s.session_rules.cap { continue; }
            if tools::has_rule_line(s.session_rules, rule) { continue; }
            s.session_rules.append(rule);
            s.session_rules.push('\n');
        }
    }
    var expired = false;
    if server.unattended {
        sync::cancel_token_mark_done(s.done);
        thread_wait(s.watchdog);
        expired = sync::cancel_token_is_canceled(s.expired);
        sync::cancel_token_release(s.done);
        sync::cancel_token_release(s.expired);
    }
    let saved = write_terminal(server, s, event, expired, cat.providers[cat.models[s.model].provider].id);
    remember_end(server, event.owner, event, expired, saved);
    if event.kind == agent::ERROR && event.data == effects::UNAVAILABLE { lost_store(s); }
    else if !saved { failure(s.request_id, -32603, "Cannot persist result file"); }
    else if expired || (server.unattended && event.kind == agent::ERROR && event.usage.last_status >= 400) {
        send_result(s.request_id, "{\"stopReason\":\"end_turn\"}");
    } else if event.kind == agent::ERROR && (event.usage.verdict == 3 || event.usage.verdict == 4) {
        let prior = event.usage.verdict == 4;
        let detail = if prior { """{"error_kind":"prior_verification_pending","message":""" }
            else { """{"error_kind":"completion_gate","kind":"completion_gate","code":"completion_gate","retryable":false,"message":""" };
        let title = if prior { "Previous workspace changes await verification" } else { "Internal error" };
        wire::emit(str("{\"jsonrpc\":\"2.0\",\"id\":", s.request_id[..], ",\"error\":{\"code\":", if prior { -32041 } else { -32603 },
            ",\"message\":\"", title, "\",\"data\":", detail, value::quoted(event.data)[..], "}}}"), s.request_id);
    } else if event.kind == agent::ERROR && !s.prompt_active {
        if event.key.len == 0 { failure(s.request_id, -32603, "Internal error", event.data); }
        else {
            wire::emit(str("{\"jsonrpc\":\"2.0\",\"id\":", s.request_id[..], ",\"error\":{\"code\":-32603,\"message\":\"Internal error\",\"data\":", event.key, "}}"), s.request_id);
        }
    } else if event.kind == agent::ERROR {
        if starts_with(event.data, "run.tool_") && event.key.len == 0 { failure(s.request_id, -32603, "Internal error", event.data); }
        else if event.key.len == 0 && event.usage.last_status == agent_http::DIAL_FAILED {
            failure(s.request_id, -32603, "Internal error", "Cannot connect to the model provider. Check the API base URL and network connection.");
        }
        else if event.key.len == 0 && event.usage.last_status >= 400 {
            let kind = if event.usage.provider_rejected { "provider_request_rejected" } else { "provider_unavailable" };
            let msg = str("Model request failed (HTTP ", event.usage.last_status, ").");
            wire::emit(str("{\"jsonrpc\":\"2.0\",\"id\":", s.request_id[..], ",\"error\":{\"code\":-32603,\"message\":\"Internal error\",\"data\":{\"code\":\"",
                kind, "\",\"error_kind\":\"", kind, "\",\"http_status\":", event.usage.last_status,
                ",\"phase\":\"model_request\",\"retryable\":false,\"message\":", value::quoted(msg)[..], "}}}"), s.request_id);
        }
        else if event.key.len == 0 { failure(s.request_id, -32603, event.data); }
        else {
            wire::emit(str("{\"jsonrpc\":\"2.0\",\"id\":", s.request_id[..], ",\"error\":{\"code\":-32602,\"message\":\"Invalid params\",\"data\":", event.key, "}}"), s.request_id);
        }
    } else if event.key == "compacted" {
        token_usage(s, event.data, event.key, event.usage);
        send_result(s.request_id, "{}");
    } else {
        token_usage(s, event.data, event.key, event.usage);
        var result = str("{\"stopReason\":", value::quoted(event.key)[..], ",\"_meta\":{\"usage\":", event.data);
        if s.prompt_id.len != 0 { format(result, ",\"promptId\":", value::quoted(s.prompt_id)[..]); }
        if event.key == "end_turn" && s.boundary_seq >= 0 {
            var boundary_id: u8[>..] = [];
            if transcript::committed_turn_boundary(s.directory, s.id, s.boundary_seq, boundary_id) {
                format(result, ",\"aster/turnBoundary\":", value::quoted(boundary_id)[..]);
            }
        }
        result.append(event.metadata);
        if event.key == "end_turn" && s.reply_title.len > 0 { format(result, ",\"sessionTitle\":", value::quoted(s.reply_title)[..]); }
        result.append("}}");
        send_result(s.request_id, result);
        // The completed turn owns both pieces of evidence. Register its
        // background job after flushing the reply and before the next frame
        // can close, reuse or change this session.
        if event.retention_prompt.len > 0 && event.retention_answer.len > 0 {
            start_memory(server, cat, event);
        }
    }
    s.pending.clear();
    sync::cancel_token_release(s.cancel);
    channel::close(s.replies);
    channel::release(s.replies);
    s.active = false;
    flush_background(s, cat.sessions_dir);
    s.prompt_active = false;
    s.boundary_seq = -1;
    s.prompt_id.clear();
    server.running--;
    promote(server, cat, event.owner);
}

fn promote(server: Server&, cat: const config::Catalog&, index: i64) {
    while !server.reader_done && !server.sessions[index].active && server.sessions[index].maintenance == 0 {
        var next: u8[>..] = [];
        var entry = Queued { owner: -1, start: 0, id_size: 0, text_size: 0, frame_size: 0, .. };
        if !take_next(server, index, next, entry) { break; }
        if entry.connection == 0 {
            dispatch(server, cat, next, entry.invalidated);
            continue;
        }
        // A new connection can initialize while the previous turn is active.
        // Its permissions and RPC ids do not apply to an older queued turn.
        let previous = server.client;
        let origin = wire::incoming;
        wire::incoming = entry.connection;
        server.client = entry.client;
        dispatch(server, cat, next, entry.invalidated);
        wire::incoming = origin;
        server.client = previous;
    }
}

// EOF can interrupt a request just before LF. Report synchronous decode
// errors, but never execute the fragment or resolve pending client calls.
fn validate_eof(line: const u8[:]) {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(line, nodes, decoded);
    if err.len > 0 || !tools::valid_text(line) { return; }
    if !valid_envelope(root) || value::text(root, "jsonrpc") != "2.0" { return; }
    let key = json::member(root, "id");
    guard key else { return; }
    let _, numeric = json::as_i64(key);
    let _, string_id = json::as_string(key);
    if !numeric && !string_id { return; }
    let method = value::text(root, "method");
    if method.len == 0 { return; }
    var detail: u8[>..] = [];
    if !request::validate(root, line, method, json::member(root, "params"), detail) {
        invalid(value::encode(key), detail);
    }
}
