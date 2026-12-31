// Single-owner ACP client. The agent performs tool execution and denies
// requests before the client can act on a pending approval.
namespace acpclient;
import std;
import os;
import path;
import json;
import uuid;
import text.unicode;
import aster_json;
import aster_os;
import aster_core.frame_chunk;
import .policy;
import aster_core.capability;
import .operation;
import .session_selection;
import .history;

struct Option {
    id: u8[..256] = "",
    name: u8[..4096] = "",
    kind: u8[..16] = "",
}

enum Request { Initialize, Catalog, Models, Create, Load, Retire, Prompt, Extension }

const MODE_CHANGED = 20;
const MODE_REJECTED = 21;
const MODEL_CHANGED = 22;
const MODEL_REJECTED = 23;
const PROMPT_FAILED = 24;
const SESSION_LIST = 25;
const FORM_REQUEST = 26;

enum SessionAction { None, Remember, Read, Next, Delete, Stop }

struct ToolOptions {
    only: u8[..2048] = "",
    excluded: u8[..2048] = "",
    allow: u8[..4096] = "",
    deny: u8[..4096] = "",
    no_agents: bool = false,
    no_questions: bool = false,
}

root struct Client {
    tool_options: ToolOptions = ToolOptions { .. },
    max_turns: i64 = 0,
    disable_web_search: bool = false,
    sandbox_profile: u8[>..] = [],
    profile_error: u8[>..] = [],
    startup_fork: bool = false,
    io: duplex::Endpoint = duplex::Endpoint { .. },
    session: u8[..256] = "",
    directories: u8[>..] = [],
    error: u8[..256] = "",
    error_code: i64 = 0,
    connect_start: i64 = 0,
    connect_budget: i64 = 0,
    timed_out: bool = false,
    disconnected: bool = false,
    interrupted: bool = false,
    unresolved: bool = false,
    active_goal: bool = false,
    running: bool = false,
    extension: u8[>..] = [],
    request: i64 = 0,
    last_control: i64 = 0,
    memory_list_request: i64 = 0,
    action_request: i64 = 0,
    action: SessionAction = .None,
    interject_request: i64 = 0,
    superseded: i64 = 0,
    previous_prompt: u8[>..] = [],
    context_request: i64 = 0,
    sessions_request: i64 = 0,
    workflow_request: i64 = 0,
    workflow_names: u8[>..] = [],
    workflow_rows: WorkflowRow[>..] = [],
    selection: u8[>..] = [],
    operation: Control = Control { .. },
    suggestion_request: i64 = 0,
    suggestion: u8[>..] = [],
    kind: Request = .Initialize,
    active: bool = false,
    interactive: bool = false,
    paired: bool = false,
    aster: bool = false,
    prompt_id: u8[>..] = [],
    available_commands: u8[>..] = [],
    current_model: u8[>..] = [],
    model_name: u8[>..] = [],
    label_bytes: i64 = 0,
    switched: bool = false,
    model_ids: u8[>..] = [],
    catalog: u8[>..] = [],
    effort: u8[..16] = "",
    preferred: u8[..16] = "",
    detecting: bool = false,
    mode: u8[..16] = "yolo",
    change_id: i64 = 0,
    next_mode: u8[..16] = "",
    next_model: u8[>..] = [],
    next_effort: u8[..16] = "",
    permission_id: u8[>..] = [],
    form_pending: bool = false,
    permission_title: u8[>..] = [],
    options: Option[>..] = [],
    chunk: u8[>..] = [],
    cursor: i64 = 0,
    partial: u8[>..] = [],
    replay: u8[>..] = [],
    replay_cursor: i64 = 0,
    lineage: branch::History = branch::History { .. },
}

fn open(client: Client&, expected_build_id: const u8[:], directory: const u8[:],
        model: const u8[:] = "", effort: const u8[:] = "", interactive: bool = false,
        resume: const u8[:] = "", continue_last: bool = false, posture: const u8[:] = "yolo",
        agent_role: const u8[:] = "", fork_session: bool = false, sandbox: const u8[:] = "",
        target: const u8[:] = "", reconnecting: bool = false) -> bool {
    if (continue_last && resume.len > 0) || resume.len > client.session.cap || !unicode::valid_utf8(resume) {
        return fail(client, "Invalid session selection");
    }
    client.directories.clear();
    var work: u8[>..] = [];
    client.timed_out = false;
    if interactive {
        var setting: u8[>..] = [];
        if !env("ASTER_CONNECT_TIMEOUT_SECS", setting) { env("GROK_CONNECT_UI_TIMEOUT_SECS", setting); }
        client.connect_budget = connect_timeout(setting);
        client.connect_start = clock_ns();
    }
    defer { client.connect_budget = 0; }
    if !connect(client, expected_build_id, directory, work, model, effort, interactive) { return false; }
    client.sandbox_profile = profile_name(sandbox);
    client.profile_error.clear();
    if target.len > 0 {
        if !client.paired || !client.aster { return fail(client, "A named session requires the paired Aster agent"); }
        if !projection::available(work, target) { return fail(client, "Session already exists. Use --resume to continue it."); }
    }
    let workspace = value::quoted(work);
    let wire = wire_mode(posture);
    if !valid_mode(wire) { return fail(client, "Invalid permission mode"); }
    client.mode = posture;
    var meta: u8[>..] = [];
    if agent_role.len > 4096 || contains(agent_role, 0) || !unicode::valid_utf8(agent_role) ||
       (agent_role.len > 0 && (!interactive || !client.paired || !client.aster)) {
        return fail(client, "Invalid agent definition for this client");
    }
    if interactive && client.paired && client.aster {
        format(meta, ",\"asterHost\":{\"role\":", value::quoted(agent_role)[..], ",\"userDefinitions\":true,\"sessionLoops\":true,\"sessionWorkflows\":true,\"mediaTools\":true}");
    }
    if client.selection.len > 0 { format(meta, ",\"asterPluginSelection\":", client.selection[..]); }
    if client.aster { format(meta, ",\"permissionPosture\":\"", wire, "\""); }
    if continue_last {
        let query = str("{\"cwd\":", workspace[..], ",\"limit\":100,\"headless\":\"",
            if interactive { "exclude" } else { "include" }, "\"}");
        if !handshake(client, .Catalog, "_aster/session/list", query) { return false; }
    } else { client.session = resume; }
    if client.session.len > 0 {
        if client.aster {
            var selected = str(model);
            var level = str(effort);
            if client.paired {
                var saved: u8[>..] = [];
                projection::selection(work, client.session, selected, level, saved);
                if saved.len > 0 {
                    let original = profile_name(saved);
                    if sandbox.len > 0 && original[..] != client.sandbox_profile[..] {
                        format(client.profile_error, "error: cannot resume this session under sandbox profile '", sandbox,
                            "' — it was created with '", saved[..], "'. Omit --sandbox to resume with '", saved[..],
                            "', or start a new session to use '", sandbox, "'.\n");
                        return fail(client, "Conflicting sandbox profile");
                    }
                    if sandbox.len == 0 { client.sandbox_profile = copy(original); }
                }
            }
            if selected.len > 0 { format(meta, ",\"aster/sessionModelId\":", value::quoted(selected)[..]); }
            if level.len > 0 { format(meta, ",\"reasoningEffort\":", value::quoted(level)[..]); }
        }
        if fork_session {
            if !client.paired || !client.aster { return fail(client, "Cannot fork without a paired Aster agent"); }
            let parent = str("{\"cwd\":", workspace[..], ",\"sessionId\":", value::quoted(client.session)[..],
                ",\"mcpServers\":[],\"_meta\":{\"noReplay\":true", meta[..], "}}");
            if !handshake(client, .Load, "session/load", parent) || !fork_latest(client, work, target) { return false; }
        }
        let load = str("{\"cwd\":", workspace[..], ",\"sessionId\":", value::quoted(client.session)[..],
            ",\"mcpServers\":[],\"_meta\":{\"noReplay\":", !interactive || reconnecting, meta[..], "}}");
        return handshake(client, .Load, "session/load", load);
    }
    if fork_session { return fail(client, "Cannot fork: session has no completed transcript boundary"); }
    if target.len > 0 { format(meta, ",\"aster/newSessionId\":", value::quoted(target)[..]); }
    let create = str("{\"cwd\":", workspace[..], ",\"mcpServers\":[],\"_meta\":{\"sessionKind\":\"",
        if interactive { "interactive" } else { "headless" }, "\"", meta[..], "}}");
    if !handshake(client, .Create, "session/new", create) { return false; }
    if target.len > 0 && client.session[..] != target { return fail(client, "Unexpected session id"); }
    return true;
}

// Match the host's profile identity rules. This field records session metadata.
fn profile_name(raw: const u8[:]) -> u8[>..] {
    var profile = str(trim(raw));
    to_lower(profile[..]);
    if profile.len == 0 || profile[..] == "none" { return str("off"); }
    if profile[..] == "readonly" { return str("read-only"); }
    return profile;
}

fn startup_error(client: const Client&, prefix: const u8[:]) {
    if client.profile_error.len > 0 { write_stderr(client.profile_error); }
    else { write_stderr(str(prefix, client.error[..], "\n")); }
}

fn fork_latest(client: Client&, directory: const u8[:], target: const u8[:]) -> bool {
    client.startup_fork = true;
    defer { client.startup_fork = false; }
    loop {
        if !fork_step(client, .Page, directory) { return false; }
        if client.lineage.cursor.len == 0 { break; }
    }
    if !client.lineage.last_complete || client.lineage.turns.len == 0 {
        return fail(client, "Cannot fork: session has no completed transcript boundary");
    }
    client.lineage.selected = client.lineage.turns.len - 1;
    client.lineage.child = target;
    if !fork_step(client, .Prefix, directory) { return false; }
    client.directories.clear();
    client.session = client.lineage.child[..];
    client.lineage = branch::History { .. };
    return true;
}

fn fork_step(client: Client&, kind: Operation, directory: const u8[:]) -> bool {
    if !operate(client, kind, directory) { return fail(client, "Cannot request session fork"); }
    let deadline = clock_ns() + 30000000000;
    var line: u8[>..] = [];
    while clock_ns() < deadline {
        let status = receive(client, line, 100);
        if status < 0 { return false; }
        if status == OP_RESULT { return true; }
        if status == OP_ERROR { return fail(client, "Session fork failed"); }
    }
    return fail(client, "ACP startup timed out");
}

fn models(client: Client&, identity: const u8[:], directory: const u8[:], version: const u8[:]) -> bool {
    var work: u8[>..] = [];
    return connect(client, identity, directory, work, "", "", false, version) &&
        handshake(client, .Models, "_aster/models/list", "{}");
}

fn connect(client: Client&, expected_build_id: const u8[:], directory: const u8[:], work: u8[>..]&,
           model: const u8[:], effort: const u8[:], interactive: bool, pager_version: const u8[:] = "") -> bool {
    close(client);
    client.error.clear();
    client.error_code = 0;
    client.interactive = interactive;
    if !realpath(directory, work) || !is_dir(work) || work.len > 3800 || !unicode::valid_utf8(work) {
        return fail(client, "Invalid ACP working directory");
    }
    if contains(model, 0) || contains(effort, 0) { return fail(client, "Invalid ACP argument"); }
    var environment: u8[>..] = [];
    if !env_all(environment) { return fail(client, "Cannot read the ACP environment"); }
    environment.push(0);
    var binary: u8[>..] = [];
    let explicit = env("ASTER_ACP_AGENT_BIN", binary);
    if !explicit && !sibling(binary) { return fail(client, "Cannot locate the paired aster-acp"); }
    var executable: u8[>..] = [];
    if !realpath(binary, executable) || stat_kind(executable, true) != 1 {
        return fail(client, "Missing aster-acp executable");
    }
    // A launcher may pass the path of the installed companion explicitly.
    // A wrapper or another copy remains external, even with an identical name.
    var paired_path: u8[>..] = [];
    var canonical: u8[>..] = [];
    let external = explicit && !(sibling(paired_path) && realpath(paired_path, canonical) && canonical[..] == executable[..]);
    if !external && !matches(executable, work, environment, expected_build_id) {
        return fail(client, "ACP build identity check failed. Rebuild or reinstall aster and aster-acp together.");
    }
    client.paired = !external;
    var argv = str(executable[..], "\0--cwd\0", work[..], "\0");
    if interactive && !external && !bind_selection(argv, client.selection) {
        return fail(client, "Invalid launcher plugin store or selection");
    }
    if client.max_turns > 0 {
        if external { return fail(client, "Turn limits require the paired Aster agent"); }
        format(argv, "--max-turns\0", client.max_turns, "\0");
    }
    let selection = client.tool_options;
    let rules = selection.allow.len > 0 || selection.deny.len > 0;
    if external && rules { return fail(client, "Permission rules require the paired Aster agent"); }
    if external && (selection.only.len > 0 || selection.excluded.len > 0 ||
                    selection.no_agents || selection.no_questions || client.disable_web_search) {
        return fail(client, "Tool filters require the paired Aster agent");
    }
    if selection.only.len > 0 { format(argv, "--tools\0", selection.only[..], "\0"); }
    if selection.excluded.len > 0 { format(argv, "--disallowed-tools\0", selection.excluded[..], "\0"); }
    if selection.no_agents { argv.append("--disallowed-tools\0task\0"); }
    if selection.no_questions { argv.append("--disallowed-tools\0ask_user,ask_user_form\0"); }
    if client.disable_web_search { argv.append("--disable-web-search\0"); }
    // The default reset belongs to session/load metadata, not the executable flag.
    if effort.len > 0 && effort != "default" { format(argv, "--reasoning-effort\0", effort, "\0"); }
    if model.len > 0 { format(argv, "--model\0", model, "\0"); }
    var config: u8[>..] = [];
    if env("ASTER_CONFIG", config) && config.len > 0 { format(argv, "--config\0", config[..], "\0"); }
    argv.push(0);
    if !duplex::create(client.io, argv, work, environment) { return fail(client, "Cannot start aster-acp"); }
    if pager_version.len > 0 {
        let init = str("{\"protocolVersion\":1,\"clientCapabilities\":{\"fs\":{},\"terminal\":false},",
            "\"_meta\":{\"clientType\":\"grok-pager\",\"clientVersion\":", value::quoted(pager_version)[..], "}}");
        return handshake(client, .Initialize, "initialize", init);
    }
    var capabilities = str("""{"protocolVersion":1,"clientCapabilities":{}""");
    if interactive || rules {
        capabilities.append(",\"_meta\":{");
        if interactive {
            capabilities.append(""""aster/terminalMarkdown":true,"aster/englishUi":true,"aster/modelDiscovery":true""");
        }
        if rules {
            if interactive { capabilities.push(','); }
            capabilities.append("\"permissionRules\":{\"allow\":[");
            append_rules(capabilities, selection.allow);
            capabilities.append("],\"deny\":[");
            append_rules(capabilities, selection.deny);
            capabilities.append("]}");
        }
        capabilities.push('}');
    }
    capabilities.push('}');
    return handshake(client, .Initialize, "initialize", capabilities);
}

fn append_rules(data: u8[>..]&, rules: const u8[:]) {
    var first = true;
    for rule in split(rules, '\n') {
        if rule.len == 0 { continue; }
        if !first { data.push(','); }
        data.append(value::quoted(rule));
        first = false;
    }
}

fn close(client: Client&) {
    duplex::close(client.io);
    client.directories.clear();
    client.session.clear();
    client.disconnected = false;
    client.interrupted = false;
    client.unresolved = false;
    client.active_goal = false;
    client.running = false;
    client.selection.clear();
    client.active = false;
    client.paired = false;
    client.aster = false;
    client.prompt_id.clear();
    client.request = 0;
    client.last_control = 0;
    client.context_request = 0;
    client.sessions_request = 0;
    client.workflow_request = 0;
    client.workflow_names.clear();
    client.workflow_rows.clear();
    client.operation = Control { .. };
    client.lineage = branch::History { .. };
    client.memory_list_request = 0;
    client.action_request = 0;
    client.action = .None;
    client.superseded = 0;
    client.previous_prompt.clear();
    client.interject_request = 0;
    client.suggestion_request = 0;
    client.suggestion.clear();
    client.available_commands.clear();
    client.current_model.clear();
    client.model_name.clear();
    client.label_bytes = 0;
    client.switched = false;
    client.model_ids.clear();
    client.catalog.clear();
    client.effort.clear();
    client.preferred.clear();
    client.detecting = false;
    client.mode = "default";
    client.change_id = 0;
    client.next_mode.clear();
    client.next_model.clear();
    client.next_effort.clear();
    clear_permission(client);
    client.cursor = 0;
    client.chunk.clear();
    client.partial.clear();
    client.replay.clear();
    client.replay_cursor = 0;
}

fn prompt(client: Client&, text: const u8[:]) -> bool {
    if text.len > 67108864 || !unicode::valid_utf8(text) { return false; }
    return prompt_blocks(client, str("[{\"type\":\"text\",\"text\":", value::quoted(text)[..], "}]"));
}

fn prompt_blocks(client: Client&, blocks: const u8[:], output_schema: const u8[:] = "") -> bool {
    if !tuipolicy::can_prompt(client.session.len > 0, client.active) { return false; }
    if output_schema.len > 0 && (!client.paired || !client.aster || client.interactive) {
        return fail(client, "Structured output requires a headless prompt on the paired Aster agent");
    }
    return send_prompt(client, blocks, false, false, output_schema);
}

// Direct Ctrl+Enter replaces the active prompt. A queued-row edit instead
// steers the current turn at the next model boundary via interject().
fn send_now(client: Client&, text: const u8[:]) -> bool {
    if !can_interrupt(client) || text.len > 67108864 || !unicode::valid_utf8(text) ||
        trim(text).len == 0 { return false; }
    return send_prompt(client, str("[{\"type\":\"text\",\"text\":", value::quoted(text)[..], "}]"), true);
}

fn can_interrupt(client: const Client&) -> bool {
    return client.kind == .Prompt && client.aster && client.interactive && client.session.len > 0 &&
        tuipolicy::interruptible(client.active, client.request, client.superseded, client.interject_request,
            client.permission_id.len > 0);
}

fn send_prompt(client: Client&, blocks: const u8[:], replace_active: bool, resume_turn: bool = false, output_schema: const u8[:] = "") -> bool {
    client.suggestion.clear();
    let id = max(client.request, client.last_control) + 1;
    var key: u8[>..] = [];
    uuid::format(uuid::v4(), key);
    let title = client.aster && client.paired && !client.interactive;
    var posture: u8[>..] = [];
    if client.aster { format(posture, ",\"permissionPosture\":\"", wire_mode(client.mode), "\""); }
    if client.aster && client.interactive && !resume_turn && client.directories.len > 0 {
        posture.append(",\"aster/additionalDirectories\":[");
        var first = true;
        for root in split(client.directories[..], 0) {
            if root.len == 0 { continue; }
            if !first { posture.push(','); }
            first = false;
            posture.append(value::quoted(root)[..]);
        }
        posture.push(']');
    }
    if output_schema.len > 0 { format(posture, ",\"outputSchema\":", output_schema); }
    let message = str("{\"jsonrpc\":\"2.0\",\"id\":", id, ",\"method\":\"session/prompt\",\"params\":{\"sessionId\":",
        value::quoted(client.session)[..], ",\"prompt\":", blocks,
        ",\"_meta\":{\"promptId\":\"", key[..], "\",\"screenMode\":\"",
        if client.interactive { "fullscreen" } else { "headless" }, "\"",
        posture[..],
        if replace_active { ",\"sendNow\":true" } else { "" },
        if resume_turn { ",\"aster/resumeInterruptedTurn\":true" } else { "" },
        if title { ",\"generateTitle\":true" } else { "" }, "}}}");
    if !send(client, message) { return false; }
    if replace_active {
        client.superseded = client.request;
        client.previous_prompt = str(client.prompt_id[..]);
        client.last_control = id;
    }
    client.prompt_id = str(key[..]);
    client.request = id;
    client.kind = .Prompt;
    client.active = true;
    return true;
}

// Reinitialize only after a transport loss. Protocol and frame errors must
// still fail closed. The loaded session owns all decisions about interrupted work.
fn reconnect(client: Client&, build_id: const u8[:], directory: const u8[:], instructions: const u8[:],
             stopping: bool, attempts: i64) -> bool {
    if !client.disconnected || !client.interactive || !client.aster || client.session.len == 0 { return false; }
    let session = str(client.session[..]);
    let posture = str(client.mode[..]);
    let model = str(client.current_model[..]);
    let effort = str(client.effort[..]);
    let profile = str(client.sandbox_profile[..]);
    if !open(client, build_id, directory, model, effort, true, session, false, posture, instructions, false, profile, "", true) {
        return false;
    }
    if !client.aster || client.session[..] != session[..] { return fail(client, "Cannot restore the previous session"); }
    // Some older servers ignore noReplay. The terminal still owns its visible
    // transcript and must not append it to itself on each reconnection.
    client.replay.clear();
    client.replay_cursor = 0;
    if !tuipolicy::resume_work(!client.active, client.interrupted || client.active_goal,
        client.running, client.unresolved, stopping, attempts) { return true; }
    if client.active_goal { return prompt(client, "/goal resume"); }
    return send_prompt(client, """[{"type":"text","text":""}]""", false, true);
}

// Keep the prompt id live while ACP acknowledges a concurrent interjection.
fn interject(client: Client&, text: const u8[:]) -> bool {
    if !can_interrupt(client) || text.len > 131072 ||
        !unicode::valid_utf8(text) || trim(text).len == 0 { return false; }
    let id = max(client.request, client.last_control) + 1;
    var key: u8[>..] = [];
    uuid::format(uuid::v4(), key);
    if !send(client, str("{\"jsonrpc\":\"2.0\",\"id\":", id,
        ",\"method\":\"_aster/interject\",\"params\":{\"sessionId\":", value::quoted(client.session)[..],
        ",\"text\":", value::quoted(text)[..], ",\"interjectionId\":\"", key[..], "\"}}")) { return false; }
    client.last_control = id;
    client.interject_request = id;
    return true;
}

fn cancel(client: Client&) -> bool {
    if !client.active { return false; }
    clear_permission(client);
    return send(client, str("{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":",
        value::quoted(client.session)[..], ",\"_meta\":{\"promptId\":\"", client.prompt_id[..], "\"}}}"));
}

// Suggestions are asynchronous. A later prompt takes precedence over an
// outstanding prediction and must not wait for it to complete.
fn suggest(client: Client&) -> bool {
    if client.active || !client.aster || !client.interactive || client.suggestion_request != 0 { return true; }
    let id = max(client.request, client.last_control) + 1;
    if !send(client, str("{\"jsonrpc\":\"2.0\",\"id\":", id,
        ",\"method\":\"_aster/suggestPrompt\",\"params\":{\"sessionId\":", value::quoted(client.session)[..],
        ",\"generation\":", id, "}}")) { return false; }
    client.request = id;
    client.suggestion_request = id;
    return true;
}

// Only a side question can run alongside a prompt. Keep both request IDs
// separate so a late response cannot settle or replace the foreground turn.
fn can_operate(client: const Client&, kind: Operation) -> bool {
    return client.paired && client.aster && client.session.len > 0 &&
        (client.interactive || (client.startup_fork && (kind == .Page || kind == .Prefix)));
}

fn operate(client: Client&, kind: Operation, arg: const u8[:] = "", workspace: const u8[:] = "") -> bool {
    if !can_operate(client, kind) ||
       client.operation.id != 0 || client.operation.cancel_id != 0 || client.permission_id.len > 0 ||
       (client.active && kind != .Question) { return false; }
    let params = if kind == .Page || kind == .Prefix {
        branch::request(client.lineage, client.session, arg, kind == .Prefix)
    } else { operation_params(kind, client.session, arg, workspace) };
    if params.len == 0 { return false; }
    let method = if kind == .Delete { "_aster/session/delete" }
        else if kind == .Worktree { "_aster/git/worktree/create_from_worktree_sync" }
        else if kind == .Reconcile { "_aster/session/reconcile_effects/v1" }
        else if kind == .Page { "_aster/session/transcript/page/v1" }
        else if kind == .Prefix { "_aster/session/fork/prefix/v1" }
        else if topic(kind).len > 0 { "_aster/session/resources/v1" }
        else if side(kind) { "_aster/btw" } else { "_aster/compact_conversation" };
    let id = max(client.request, client.last_control) + 1;
    let message = str("{\"jsonrpc\":\"2.0\",\"id\":", id, ",\"method\":\"", method, "\",\"params\":", params[..], "}");
    if !send(client, message) { return false; }
    client.last_control = id;
    client.operation = Control { id: id, kind: kind, .. };
    return true;
}

fn cancel_question(client: Client&) -> bool {
    if client.operation.id == 0 || !side(client.operation.kind) || client.operation.cancel_id != 0 { return true; }
    let id = max(client.request, client.last_control) + 1;
    if !send(client, str("{\"jsonrpc\":\"2.0\",\"id\":", id,
        ",\"method\":\"_aster/btw/cancel\",\"params\":{\"sessionId\":", value::quoted(client.session)[..],
        ",\"threadId\":\"", if client.operation.kind == .Recap { "recap" } else { "default" }, "\"}}")) { return false; }
    client.last_control = id;
    client.operation.cancel_id = id;
    return true;
}

// A read-only snapshot must not take ownership of a running prompt.
fn request_sessions(client: Client&, work: const u8[:], query: const u8[:]) -> bool {
    if !client.aster || !client.interactive || client.session.len == 0 || client.sessions_request != 0 { return false; }
    let id = max(client.request, client.last_control) + 1;
    if !send(client, str("{\"jsonrpc\":\"2.0\",\"id\":", id,
        ",\"method\":\"_aster/session/list\",\"params\":{\"cwd\":", value::quoted(work)[..],
        ",\"query\":", value::quoted(query)[..], ",\"limit\":100,\"headless\":\"exclude\"}}")) { return false; }
    client.last_control = id;
    client.sessions_request = id;
    return true;
}

fn request_context(client: Client&) -> bool {
    if !client.interactive || !client.aster || client.session.len == 0 { return false; }
    if client.context_request != 0 { return true; }
    let id = max(client.request, client.last_control) + 1;
    if !send(client, str("{\"jsonrpc\":\"2.0\",\"id\":", id,
        ",\"method\":\"_aster/session/info\",\"params\":{\"sessionId\":", value::quoted(client.session)[..], "}}")) {
        return false;
    }
    client.last_control = id;
    client.context_request = id;
    return true;
}

// Use the original, opaque request id displayed by the caller. Neither a stale
// UI event nor an unadvertised option can select a new permission grant.
fn select_option(client: Client&, request_id: const u8[:], index: i64) -> bool {
    if !tuipolicy::can_select(request_id.len > 0, request_id == client.permission_id[..], client.options.len, index) {
        return false;
    }
    let selected = value::quoted(client.options[index].id);
    let response = str("{\"jsonrpc\":\"2.0\",\"id\":", request_id,
        ",\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":", selected[..], "}}}");
    clear_permission(client);
    return send(client, response);
}

fn form_identity(text: const u8[:]) -> bool {
    if text.len > 128 || trim(text).len == 0 { return false; }
    each_utf8(text) { cp => if cp < 32 || (cp >= 127 && cp < 160) { return false; } }
    return true;
}

fn request_form(client: Client&, key: json::Node?, params: json::Node?) -> i32 {
    let session = value::text(params, "sessionId");
    let meta = json::member(params, "_meta");
    let _, prompt = json::as_string(json::member(params, "prompt"));
    let spec = value::text(params, "spec");
    if !value::fields(params, " sessionId formId prompt spec format _meta ") || !prompt || spec.len == 0 ||
       (meta && !value::is_object(meta) && value::encode(meta)[..] != "null") ||
       !form_identity(session) || !form_identity(value::text(params, "formId")) ||
       value::text(params, "format") != "json-render" ||
       !tuipolicy::permission_owner(client.active, client.session.len > 0, session == client.session[..]) {
        return if invalid_form(client, value::encode(key)) { 1 } else { -1 };
    }
    clear_permission(client);
    client.form_pending = true;
    value::write(client.permission_id, key);
    if !client.interactive {
        return if reply_form(client, client.permission_id, """{"outcome":"cancel"}""") { 1 } else { -1 };
    }
    return FORM_REQUEST;
}

fn invalid_form(client: Client&, id: const u8[:]) -> bool {
    return send(client, str("{\"jsonrpc\":\"2.0\",\"id\":", id,
        ",\"error\":{\"code\":-32602,\"message\":\"invalid form request\"}}"));
}

fn reply_form(client: Client&, id: const u8[:], result: const u8[:]) -> bool {
    if !tuipolicy::form_reply(client.active, client.form_pending, id.len > 0, id == client.permission_id[..]) { return false; }
    let sent = if result.len == 0 { invalid_form(client, id) }
        else { send(client, str("{\"jsonrpc\":\"2.0\",\"id\":", id, ",\"result\":", result, "}")) };
    clear_permission(client);
    return sent;
}

fn dismiss(client: Client&, request_id: const u8[:]) -> bool {
    if client.form_pending || request_id.len == 0 || request_id != client.permission_id[..] { return false; }
    let response = str("{\"jsonrpc\":\"2.0\",\"id\":", request_id,
        ",\"result\":{\"outcome\":{\"outcome\":\"cancelled\"}}}");
    clear_permission(client);
    return send(client, response);
}

fn clear_permission(client: Client&) {
    client.form_pending = false;
    client.permission_id.clear();
    client.permission_title.clear();
    client.options.clear();
}

// 0 timeout, 1 notification or handled server request, 2 matching response,
// 3 interactive permission, 4 delivered interjection, 5 rejected interjection,
// 6 recoverable session command failure, 7 context response, -1 terminal error.
// Setting replies are independent of the active prompt (MODE_CHANGED etc.).
fn receive(client: Client&, line: u8[>..]&, timeout_ms: i32) -> i32 {
    line.clear();
    if client.request == 0 || timeout_ms < 0 { return -1; }
    if client.replay_cursor < client.replay.len && !(client.kind == .Load && client.active) {
        let start = client.replay_cursor;
        let end = start + find(client.replay[start..], "\n");
        line.append(client.replay[start..end]);
        client.replay_cursor = end + 1;
        if client.replay_cursor == client.replay.len { client.replay.clear(); client.replay_cursor = 0; }
        return 1;
    }
    let deadline = clock_ns() + (timeout_ms as i64) * 1000000;
    loop {
        if client.cursor < client.chunk.len {
            let status = frames::consume(client.partial, client.chunk, client.cursor);
            if status < 0 { fail(client, "ACP frame exceeds 64 MiB"); return -1; }
            if status == 1 {
                line.append(trim(client.partial[..]));
                client.partial.clear();
                return dispatch(client, line);
            }
        }
        client.chunk.clear();
        client.cursor = 0;
        let remaining = max(0, (deadline - clock_ns()) / 1000000);
        let n = duplex::pull(client.io, client.chunk, min(remaining, 10) as i32);
        if n < 0 {
            if client.interactive && client.aster && client.session.len > 0 {
                duplex::close(client.io);
                client.disconnected = true;
                client.error = "ACP connection closed";
            } else { fail(client, "ACP connection closed"); }
            return -1;
        }
        if n == 0 && clock_ns() >= deadline { return 0; }
        if n > 0 && clock_ns() > deadline && timeout_ms > 0 { return 0; }
    }
}

fn sibling(out: u8[>..]&) -> bool {
    var image: u8[>..] = [];
    var canonical: u8[>..] = [];
    var system: u8[>..] = [];
    if !product::executable(image) || !realpath(image, canonical) || !host_os(system) { return false; }
    path::join(path::dir(canonical), if system[..] == "windows" { "aster-acp.exe" } else { "aster-acp" }, out);
    return path::is_abs(out);
}

fn matches(binary: const u8[:], work: const u8[:], environment: const u8[:], expected: const u8[:]) -> bool {
    if expected.len == 0 { return false; }
    var child = owned_child::Handle { .. };
    if !owned_child::start(child, str(binary, "\0--build-id\0\0"), work, environment, "") { return false; }
    defer owned_child::close(child);
    var output: u8[>..] = [];
    var errors: u8[>..] = [];
    let deadline = clock_ns() + 10000000000;
    while clock_ns() < deadline {
        let mask = owned_child::poll(child, "", 10);
        let a = owned_child::read_stream(child, false, output, 4096);
        let b = owned_child::read_stream(child, true, errors, 4096);
        if mask < 0 || a == -1 || b == -1 || output.len + errors.len > 4096 { break; }
        if mask & 4 != 0 && a <= 0 && b <= 0 {
            return owned_child::wait(child) == 0 && trim(output[..]) == expected;
        }
    }
    owned_child::stop(child);
    return false;
}

fn fail(client: Client&, message: const u8[:]) -> bool {
    close(client);
    client.error = message;
    return false;
}

fn send(client: Client&, message: const u8[:]) -> bool {
    if !tuipolicy::line_fits(0, message.len) { return fail(client, "ACP frame exceeds 64 MiB"); }
    let frame = str(message, "\n");
    var sent = 0;
    let deadline = clock_ns() + 10000000000;
    while sent < frame.len {
        let n = duplex::push(client.io, frame[sent..], 10);
        if n < 0 || clock_ns() >= deadline { return fail(client, "Cannot send ACP request"); }
        sent += n;
    }
    return true;
}

// The personal startup budget covers all steps, including session selection.
// Its 12.5s floor allows settings, eager auth and the same slack as the pager.
fn connect_timeout(setting: const u8[:]) -> i64 {
    let seconds, valid = parse_uint(trim(setting));
    if !valid || seconds == 0 { return 30000000000; }
    if seconds < 13 { return 12500000000; }
    if seconds > 9223372036 { return 9223372036854775807; }
    return (seconds as i64) * 1000000000;
}

fn handshake(client: Client&, kind: Request, method: const u8[:], params: const u8[:]) -> bool {
    if kind == .Extension {
        client.extension.clear();
        client.error.clear();
        client.error_code = 0;
    }
    let id = max(client.request, client.last_control) + 1;
    let message = str("{\"jsonrpc\":\"2.0\",\"id\":", id, ",\"method\":\"", method, "\",\"params\":", params, "}");
    if !send(client, message) { return false; }
    client.request = id;
    client.kind = kind;
    client.active = true;
    let startup = client.connect_budget > 0;
    let start = if startup { client.connect_start } else { clock_ns() };
    let budget = if startup { client.connect_budget } else if kind == .Extension { 120000000000 } else { 30000000000 };
    var line: u8[>..] = [];
    while clock_ns() - start < budget {
        let status = receive(client, line, 100);
        if status < 0 { return false; }
        if status == 2 { return true; }
    }
    client.timed_out = startup;
    return fail(client, "ACP startup timed out");
}

fn scoped_catalog(result: json::Node?) -> bool {
    let sessions = json::member(result, "sessions");
    let meta = json::member(result, "_meta");
    let catalog = json::member(meta, "asterCode/sessionCatalog");
    return value::text(meta, "aster/listScope") == "cwd" &&
        value::text(catalog, "schema") == "aster.code.session-catalog.v1" && value::is_array(sessions);
}

fn recent(result: json::Node?, interactive: bool) -> const u8[:] {
    if !scoped_catalog(result) { return ""; }
    let sessions = json::member(result, "sessions");
    guard sessions else { return ""; }
    json::each(sessions) { entry =>
        let messages = value::number(entry, "numMessages", -1);
        if messages >= 0 && (interactive || messages > 0) && value::text(entry, "source") == "local" &&
            (!interactive || value::text(entry, "sessionKind") == "interactive") {
            return value::text(entry, "id");
        }
    }
    return "";
}

// These two CLI modes refine a normal ACP permission request. The paired
// server still applies workspace scope, explicit denials and preflight.
fn wire_mode(mode: const u8[:]) -> const u8[:] {
    return if mode == "dontAsk" || mode == "acceptEdits" { "default" } else { mode };
}

fn automatic_edit(client: const Client&, call: json::Node?) -> bool {
    if !client.paired || !client.aster || client.mode[..] != "acceptEdits" ||
       value::text(call, "kind") != "edit" || value::text(call, "status") != "pending" ||
       !value::is_object(json::member(call, "rawInput")) { return false; }
    let name = value::text(call, "title");
    return name == "write" || name == "edit" || name == "patch" || name == "office_file";
}

fn permission(client: Client&, key: json::Node?, params: json::Node?) -> i32 {
    let choices = json::member(params, "options");
    let title = value::text(json::member(params, "toolCall"), "title");
    if !tuipolicy::permission_owner(client.active, client.session.len > 0, value::text(params, "sessionId") == client.session[..]) ||
        title.len == 0 || !value::is_array(choices) {
        fail(client, "Invalid ACP permission request");
        return -1;
    }
    // The agent can time out a previous request and ask again on the same turn.
    clear_permission(client);
    value::write(client.permission_id, key);
    let question = json::member(json::member(params, "_meta"), "question");
    if !question && automatic_edit(client, json::member(params, "toolCall")) {
        if !parse_options(client.options, choices) { fail(client, "Invalid ACP permission options"); return -1; }
        for i in client.options.len {
            if client.options[i].kind[..] == "allow_once" && client.options[i].id[..] == "allow-once" {
                return if select_option(client, client.permission_id, i) { 1 } else { -1 };
            }
        }
    }
    if !client.interactive || (client.mode[..] == "dontAsk" && !question) {
        return if dismiss(client, client.permission_id) { 1 } else { -1 };
    }
    client.permission_title.append(title);
    if client.options.len == 0 && !parse_options(client.options, choices) {
        fail(client, "Invalid ACP permission options");
        return -1;
    }
    return 3;
}

fn parse_options(options: Option[>..]&, choices: json::Node?) -> bool {
    if choices {
        json::each(choices) { choice =>
            let id = value::text(choice, "optionId");
            let name = value::text(choice, "name");
            let kind = value::text(choice, "kind");
            var item = Option { .. };
            if id.len == 0 || id.len > item.id.cap || name.len == 0 || name.len > item.name.cap ||
                !tuipolicy::option_fits(options.len) || (kind != "allow_once" && kind != "allow_always" &&
                kind != "reject_once" && kind != "reject_always") { return false; }
            for previous in options { if previous.id[..] == id { return false; } }
            item.id = id;
            item.name = name;
            item.kind = kind;
            options.push(item);
        }
    }
    return options.len > 0;
}

// A failed listing does not invalidate the session. Only the paired server's
// known storage failures are recoverable, never an arbitrary request error.
fn goal_timeout(error: json::Node?) -> bool {
    let detail = json::member(error, "data");
    let _, valid = json::as_bool(json::member(json::member(detail, "recovery"), "goalSaved"));
    return valid && value::number(error, "code") == -32602 &&
        value::text(detail, "error_kind") == "goal_planning_timeout" && value::text(detail, "code") == "goal.planning_timeout";
}

fn memory_list_failure(error: json::Node?) -> bool {
    if !value::fields(error, " code message data ") || value::number(error, "code") != -32602 ||
       value::text(error, "message") != "Invalid params" { return false; }
    let detail = value::text(error, "data");
    return detail == "failed: Cannot read the durable memory collection safely." ||
        detail == "failed: Invalid stored memory record." || detail == "busy: Memory owner is unavailable." ||
        detail == "limit: Memory inspection exceeds 16 MiB.";
}

fn action_failure(action: SessionAction, error: json::Node?) -> bool {
    if !value::fields(error, " code message data ") || value::number(error, "code") != -32602 ||
       value::text(error, "message") != "Invalid params" { return false; }
    let detail = value::text(error, "data");
    if action == .Stop { return detail == "task is not running, is not cancellable, or does not belong to this session"; }
    if action == .Remember {
        return detail == "Sensitive text was not saved." || detail == "Cannot timestamp the memory note." ||
            detail == "Cannot save the memory note.";
    }
    if action == .None { return false; }
    if memory_list_failure(error) { return true; }
    if action == .Next {
        return detail == "conflict: Memory catalog changed. Refresh the list." ||
            detail == "invalid: Invalid memory cursor." || detail == "invalid: Cursor is outside the catalog.";
    }
    return detail == "missing: Memory record unavailable." || (action == .Delete &&
        (detail == "conflict: Memory record changed. Inspect it again." || detail == "failed: Cannot publish the deletion."));
}

fn dispatch(client: Client&, line: const u8[:]) -> i32 {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let packet, err = json::parse(line, nodes, decoded);
    if err.len > 0 || !unicode::valid_utf8(line) || !value::fields(packet, " jsonrpc id method params result error _meta ") ||
        value::text(packet, "jsonrpc") != "2.0" {
        fail(client, "Invalid ACP frame");
        return -1;
    }
    let result = json::member(packet, "result");
    let error = json::member(packet, "error");
    if json::member(packet, "method") {
        let method = value::text(packet, "method");
        let params = json::member(packet, "params");
        let sid = value::text(params, "sessionId");
        if method.len == 0 || result || error || (client.session.len > 0 && sid.len > 0 && sid != client.session[..] &&
            !(method == "_aster/form/request" && json::member(packet, "id"))) ||
            (method == "session/update" && sid.len == 0) {
            fail(client, "Unexpected ACP event");
            return -1;
        }
        let key = json::member(packet, "id");
        if key {
            let _, numeric = json::as_i64(key);
            let _, string_id = json::as_string(key);
            if !numeric && !string_id { fail(client, "Invalid ACP request id"); return -1; }
            let form = method == "_aster/form/request";
            if method == "session/request_permission" { return permission(client, key, params); }
            if form { return request_form(client, key, params); }
            let reply = ",\"error\":{\"code\":-32601,\"message\":\"Method unavailable\"}}";
            if !send(client, str("{\"jsonrpc\":\"2.0\",\"id\":", value::encode(key)[..], reply)) { return -1; }
        } else if method == "session/update" || (method == "_aster/session/transcript/update" &&
                  client.aster && sid.len > 0 && value::text(params, "schema") == "aster.acp.session-transcript-update.v1" &&
                  value::flag(json::member(params, "_meta"), "isReplay")) {
            let update = json::member(params, "update");
            if method == "session/update" && value::text(update, "sessionUpdate") == "available_commands_update" {
                let commands = json::member(update, "availableCommands");
                if !value::is_array(commands) { fail(client, "Invalid ACP command list"); return -1; }
                client.available_commands.clear();
                value::write(client.available_commands, commands);
            }
            // The transcript stream also carries typed replay entries (including
            // compaction). Connection notifications must never enter the transcript.
            if client.kind == .Load && client.active && client.interactive {
                if !tuipolicy::line_fits(client.replay.len, line.len) {
                    fail(client, "ACP replay exceeds 64 MiB");
                    return -1;
                }
                client.replay.append(line);
                client.replay.push('\n');
            }
        } else if method == "_aster/models/update" {
            set_session_model(client, params);
        }
        return 1;
    }
    let id = value::number(packet, "id", -1);
    if tuipolicy::setting_reply(client.change_id, client.last_control, id) {
        if (error && result) || (!error && !value::is_object(result)) {
            fail(client, "Invalid ACP setting response");
            return -1;
        }
        client.change_id = 0;
        if client.next_mode.len > 0 {
            if !error { client.mode = client.next_mode; }
            client.next_mode.clear();
            return if error { MODE_REJECTED } else { MODE_CHANGED };
        }
        if !error {
            let resolved = value::text(json::member(result, "_meta"), "reasoningEffort");
            if resolved.len > 0 && !config::set_effort(client.next_effort, resolved) {
                fail(client, "Invalid ACP reasoning effort");
                return -1;
            }
            client.switched = client.current_model[..] != client.next_model[..] || client.effort[..] != client.next_effort[..];
            client.effort = client.next_effort;
            client.current_model = str(client.next_model[..]);
            refresh_label(client);
        }
        client.next_model.clear();
        client.next_effort.clear();
        return if error { MODEL_REJECTED } else { MODEL_CHANGED };
    }
    if client.superseded != 0 {
        if tuipolicy::retired_reply(client.active, client.superseded, client.request, id) {
            if error || value::text(result, "stopReason").len == 0 {
                fail(client, "Invalid replaced prompt response");
                return -1;
            }
            client.superseded = 0;
            client.previous_prompt.clear();
            return 4;
        }
        // The queue can reject the new prompt before cancelling the old one.
        if id == client.request && error && !result {
            client.request = client.superseded;
            client.prompt_id = str(client.previous_prompt[..]);
            client.superseded = 0;
            client.previous_prompt.clear();
            return 5;
        }
        if id == client.request {
            fail(client, "Out-of-order prompt response");
            return -1;
        }
    }
    if client.interject_request != 0 && id == client.interject_request {
        client.interject_request = 0;
        if !client.active || client.kind != .Prompt || id <= client.request || (result && error) ||
            (!error && !value::is_object(result)) {
            fail(client, "Unexpected interjection response");
            return -1;
        }
        return if !error && value::flag(result, "ok") { 4 } else { 5 };
    }
    if client.sessions_request != 0 && id == client.sessions_request {
        client.sessions_request = 0;
        if (error && result) || (!error && !scoped_catalog(result)) {
            fail(client, "Invalid session catalog");
            return -1;
        }
        return SESSION_LIST;
    }
    if id > 0 && (id == client.operation.id || id == client.operation.cancel_id) {
        let cancelling = id == client.operation.cancel_id;
        if !can_operate(client, client.operation.kind) || (error && result) ||
           (error && (!value::fields(error, " code message data ") || value::number(error, "code") == 0 ||
                      value::text(error, "message").len == 0)) ||
           (!error && !(if cancelling { value::fields(result, " ") }
               else if client.operation.kind == .Page { branch::collect(client.lineage, client.session, result) }
               else if client.operation.kind == .Prefix { branch::published(client.lineage, client.session, result) }
               else { accepted(client.operation.kind, result, client.session) })) {
            fail(client, "Invalid session operation response");
            return -1;
        }
        if cancelling { client.operation.cancel_id = 0; return 1; }
        client.operation.id = 0;
        return if error { OP_ERROR } else { OP_RESULT };
    }
    if client.workflow_request != 0 && id == client.workflow_request {
        client.workflow_request = 0;
        if error && !result { return 1; }
        if error || !resource_result(.Workflows, result, client.session) {
            fail(client, "Invalid workflow catalog");
            return -1;
        }
        let items = json::member(result, "items");
        if items {
            json::each(items) { item =>
                let name = value::text(item, "name");
                if workflow_id(name) { format(client.workflow_names, name, "\n"); }
            }
        }
        return 1;
    }
    if client.context_request != 0 && id == client.context_request {
        client.context_request = 0;
        let info = json::member(result, "result");
        if !client.aster || !client.interactive || client.session.len == 0 || (result && error) ||
            (!error && (!value::is_object(info) || value::text(info, "sessionId") != client.session[..])) {
            fail(client, "Unexpected context response");
            return -1;
        }
        return 7;
    }
    if client.suggestion_request != 0 && id == client.suggestion_request {
        client.suggestion_request = 0;
        if !error && client.request == id && value::number(result, "generation", -1) == id {
            let suggestion = value::text(result, "suggestion");
            if suggestion.len <= 16384 && unicode::valid_utf8(suggestion) {
                for byte in suggestion { if byte < 32 || byte == 127 { return 1; } }
                client.suggestion.append(suggestion);
            }
        }
        return 1;
    }
    if !tuipolicy::current_reply(client.active, client.request, id) || (error && result) {
        fail(client, "Unexpected ACP response");
        return -1;
    }
    // One-shot extension replies carry an inner result/error envelope.
    // Consume it only after the normal id and JSON-RPC checks above.
    if client.kind == .Extension {
        client.active = false;
        client.extension.clear();
        if error {
            client.error_code = value::number(error, "code");
            if !value::fields(error, " code message data ") || client.error_code == 0 || value::text(error, "message").len == 0 {
                fail(client, "Invalid ACP error response");
                return -1;
            }
            let detail, present = json::as_string(json::member(error, "data"));
            if present && detail.len <= 16384 && client.paired { json::format_string(client.extension, detail); }
            // A correlated request failure leaves the stream usable for a batch.
            client.error = "ACP request failed";
            return -1;
        }
        let inner = json::member(result, "result");
        let fault = json::member(result, "error");
        if !value::fields(result, " result error ") || !inner || value::encode(inner)[..] == "null" ||
           (fault && value::encode(fault)[..] != "null") {
            fail(client, "ACP response missing result field");
            return -1;
        }
        value::write(client.extension, inner);
        return 2;
    }
    let listing = id > 0 && id == client.memory_list_request;
    let action = if id > 0 && id == client.action_request { client.action } else { SessionAction.None };
    client.memory_list_request = 0;
    client.action_request = 0;
    client.action = .None;
    if error {
        if (listing || action != .None) && client.kind == .Prompt && client.interactive && client.aster && client.paired &&
           client.permission_id.len == 0 && client.interject_request == 0 &&
           value::fields(packet, " jsonrpc id error ") &&
           ((listing && memory_list_failure(error)) || action_failure(action, error)) {
            client.active = false;
            return 6;
        }
        client.error_code = value::number(error, "code");
        if client.kind == .Retire && client.paired && client.aster && client.error_code == -32602 {
            let reason = value::text(error, "data");
            if reason == "Invalid workspace" || reason == "Session busy or outside requested workspace" ||
                reason == "Unknown session or snapshot did not match" {
                fail(client, str("Invalid params: ", value::quoted(reason)[..]));
                return -1;
            }
        }
        // A valid, correlated turn failure ends that turn, not the process.
        // Do not forward an arbitrary server message or an untrusted diagnostic.
        if !listing && client.kind == .Prompt && client.interactive && client.aster && client.session.len > 0 &&
           client.permission_id.len == 0 && client.interject_request == 0 && client.superseded == 0 &&
           (client.error_code == -32603 || client.error_code == -32041 || goal_timeout(error)) &&
           value::fields(packet, " jsonrpc id error ") && value::text(error, "message").len > 0 {
            client.active = false;
            return PROMPT_FAILED;
        }
        fail(client, "ACP request failed");
        return -1;
    }
    if !value::is_object(result) { fail(client, "Missing ACP result"); return -1; }
    if client.kind == .Initialize {
        if value::number(result, "protocolVersion") != 1 { fail(client, "Incompatible ACP version"); return -1; }
        let meta = json::member(result, "_meta");
        client.aster = value::flag(meta, "asterCode");
        let commands = json::member(meta, "availableCommands");
        if value::is_array(commands) { value::write(client.available_commands, commands); }
    } else if client.kind == .Models {
        var current: u8[>..] = [];
        var ids: u8[>..] = [];
        if !read_models(result, current, ids) {
            fail(client, "Invalid ACP model state");
            return -1;
        }
        client.current_model.clear();
        client.model_name.clear();
        client.current_model.append(current[..]);
        client.model_ids.append(ids[..]);
    } else if client.kind == .Retire {
        if !client.paired || !client.aster || !accepted(.Delete, result, "") {
            fail(client, "companion did not confirm session deletion");
            return -1;
        }
    } else if client.kind == .Catalog {
        let sid = recent(result, client.interactive);
        if sid.len == 0 || sid.len > client.session.cap {
            fail(client, "No session found for current directory. Use 'aster' to start a new session.");
            return -1;
        }
        client.session = sid;
    } else if client.kind == .Create || client.kind == .Load {
        let sid = value::text(result, "sessionId");
        if client.kind == .Create {
            if sid.len == 0 || sid.len > client.session.cap { fail(client, "Invalid ACP session id"); return -1; }
            client.session = sid;
        } else if sid.len > 0 && sid != client.session[..] { fail(client, "Wrong ACP session id"); return -1; }
        else if client.interactive && client.aster {
            let meta = json::member(result, "_meta");
            let ids = json::member(meta, "unresolvedObligationIds");
            client.running = value::text(meta, "aster/runningPromptId").len > 0;
            client.interrupted = value::flag(meta, "interruptedTurnResumable");
            client.active_goal = value::flag(meta, "activeGoalResumable");
            client.unresolved = value::flag(meta, "interruptedTurnUnresolvedTool") || value::text(meta, "recoveryError").len > 0;
            if ids && (!value::is_array(ids) || ids.first) { client.unresolved = true; }
        }
        let mode = value::text(json::member(result, "modes"), "currentModeId");
        if mode.len > 0 && mode != wire_mode(client.mode) {
            if mode != "default" && mode != "plan" { fail(client, "Unexpected ACP permission mode"); return -1; }
            client.mode = mode;
        }
        set_session_model(client, json::member(result, "models"));
    } else if value::text(result, "stopReason").len == 0 { fail(client, "Missing ACP stop reason"); return -1; }
    clear_permission(client);
    client.active = false;
    return 2;
}

fn valid_mode(mode: const u8[:]) -> bool {
    return mode == "default" || mode == "plan" || mode == "auto" || mode == "yolo";
}

fn change_mode(client: Client&, mode: const u8[:]) -> bool {
    if !valid_mode(mode) || client.change_id != 0 || client.session.len == 0 { return false; }
    let id = max(client.request, client.last_control) + 1;
    if !send(client, str("{\"jsonrpc\":\"2.0\",\"id\":", id,
        ",\"method\":\"session/set_mode\",\"params\":{\"sessionId\":", value::quoted(client.session)[..],
        ",\"modeId\":\"", mode, "\"}}")) { return false; }
    client.last_control = id;
    client.change_id = id;
    client.next_mode = mode;
    return true;
}

fn change_model(client: Client&, model: const u8[:], effort: const u8[:]) -> bool {
    if client.change_id != 0 || client.session.len == 0 || model.len == 0 || !display_id(model) { return false; }
    var extra: u8[>..] = [];
    if effort.len > 0 {
        if !config::set_effort(client.next_effort, effort) { return false; }
        format(extra, ",\"_meta\":{\"reasoningEffort\":", value::quoted(effort)[..], "}");
    } else { client.next_effort = client.effort; }
    let id = max(client.request, client.last_control) + 1;
    if !send(client, str("{\"jsonrpc\":\"2.0\",\"id\":", id,
        ",\"method\":\"session/set_model\",\"params\":{\"sessionId\":", value::quoted(client.session)[..],
        ",\"modelId\":", value::quoted(model)[..], extra[..], "}}")) { return false; }
    client.last_control = id;
    client.change_id = id;
    client.next_model = str(model);
    client.suggestion.clear();
    return true;
}

// Keep the wire identifier distinct from the display name. A catalog refresh
// may arrive before set_model completes, including for a rejected change.
fn set_session_model(client: Client&, state: json::Node?) {
    let id = value::text(state, "currentModelId");
    let rows = json::member(state, "availableModels");
    if id.len == 0 || !display_id(id) { return; }
    if client.next_model.len == 0 {
        client.current_model = str(id);
        client.effort.clear();
    }
    client.catalog.clear();
    if value::is_array(rows) { value::write(client.catalog, rows); }
    refresh_label(client, client.next_model.len == 0);
}

fn refresh_label(client: Client&, read_effort: bool = false) {
    client.model_name.clear();
    client.label_bytes = 0;
    client.preferred.clear();
    client.detecting = false;
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let rows, err = json::parse(client.catalog, nodes, decoded);
    if err.len > 0 || !value::is_array(rows) { return; }
    guard rows else { return; }
    json::each(rows) { item =>
        if value::text(item, "modelId") == client.current_model[..] {
            let name = value::text(item, "name");
            if name.len > 0 && display_id(name) { client.model_name.append(name); }
            else { client.model_name.append(client.current_model[..]); }
            client.label_bytes = client.model_name.len;
            let meta = json::member(item, "_meta");
            if read_effort { config::set_effort(client.effort, value::text(meta, "reasoningEffort")); }
            config::set_effort(client.preferred, value::text(meta, "defaultReasoningEffort"));
            client.detecting = value::text(meta, "capabilitiesStatus") == "loading";
            if client.detecting { client.model_name.append(" (detecting…)"); }
            else if client.effort.len > 0 { format(client.model_name, " (", client.effort[..], ")"); }
            else if client.preferred.len > 0 { format(client.model_name, " (", client.preferred[..], ")"); }
            return;
        }
    }
}

fn display_model(client: const Client&) -> const u8[:] {
    return if client.model_name.len > 0 { client.model_name[..] } else { client.current_model[..] };
}

fn read_models(result: json::Node?, current: u8[>..]&, ids: u8[>..]&) -> bool {
    let problem = json::member(result, "error");
    let state = json::member(result, "result");
    let rows = json::member(state, "availableModels");
    let raw, valid = json::as_string(json::member(state, "currentModelId"));
    if (problem && value::encode(problem)[..] != "null") || !valid || !display_id(raw) ||
        !value::is_array(rows) { return false; }
    current.append(raw);
    guard rows else { return false; }
    json::each(rows) { item =>
        let model = value::text(item, "modelId");
        if model.len == 0 || !display_id(model) { return false; }
        if ids.len > 0 { ids.push('\n'); }
        ids.append(model);
    }
    return true;
}

fn display_id(id: const u8[:]) -> bool {
    for byte in id { if byte < 32 || byte == 127 { return false; } }
    return true;
}

// An explicit launcher may bind a managed selection to the paired process.
// Neither ACP messages nor the workspace can choose the store directory.
fn bind_selection(argv: u8[>..]&, selection: u8[>..]&) -> bool {
    var root: u8[>..] = [];
    var cursor: u8[>..] = [];
    let has_root = env("ASTER_PLUGIN_STORE", root);
    let has_cursor = env("ASTER_PLUGIN_SELECTION", cursor);
    if !has_root && !has_cursor { return true; }
    if !has_root || !has_cursor || !path::is_abs(root) || root.len > 3600 ||
        cursor.len > 1024 || !unicode::valid_utf8(cursor) { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let item, err = json::parse(cursor, nodes, strings);
    if err.len != 0 || !value::fields(item, " selectionId generation revision ") ||
       value::text(item, "selectionId").len == 0 || value::number(item, "generation") < 1 ||
       value::text(item, "revision").len != 71 { return false; }
    format(argv, "--plugin-store\0", root[..], "\0");
    selection.append(value::encode(item)[..]);
    return true;
}

// Fetch names when the user starts completing a workflow, without taking
// ownership of a foreground prompt or displaying the catalog modal.
fn request_workflow_names(client: Client&) -> bool {
    if !client.aster || !client.paired || !client.interactive || client.session.len == 0 { return false; }
    if client.workflow_request != 0 { return true; }
    let params = operation_params(.Workflows, client.session, "");
    let id = max(client.request, client.last_control) + 1;
    if !send(client, str("{\"jsonrpc\":\"2.0\",\"id\":", id,
        ",\"method\":\"_aster/session/resources/v1\",\"params\":", params[..], "}")) { return false; }
    client.last_control = id;
    client.workflow_request = id;
    client.workflow_names.clear();
    return true;
}
