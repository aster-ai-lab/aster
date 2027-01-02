import std;
import uuid;
import .transport;
import .agent_profile;
import aster_web.circuit;
import .observation;
import time;
import .replay;
import os;
import json;
import toml;
import text.unicode;
import channel;
import sync;
import aster_core;
import aster_core.recurring;
import aster_core.workflow;
import .connections;

const ACP_VERSION = "9.5.4";

struct Session {
    circuit: breaker::Scope = breaker::Scope { .. },
    family: taskhost::Family = taskhost::Family { .. },
    epoch: i64 = 0,
    last_request: u8[..16000] = "",
    last_answer: u8[..24000] = "",
    reply_title: u8[..512] = "",
    id: u8[..128] = "",
    directory: u8[..4096] = "",
    workspace: u8[..4096] = "",
    state: u8[..4096] = "",
    turns: i64 = 0,
    messages: i64 = 0,
    usage: agent::Usage = agent::Usage { .. },
    background: agent::Usage = agent::Usage { .. },
    used: i64 = 0,
    measured_context: bool = false,
    client_workspace: u8[..4096] = "",
    connectors: i64 = -1,
    host: tools::HostFeatures = tools::HostFeatures { .. },
    wiki_root: u8[..4096] = "",
    role: u8[..4096] = "",
    session_loops: bool = false,
    session_workflows: bool = false,
    generation: bool = false,
    use_definitions: bool = false,
    source_review: bool = false,
    model: i64 = -1,
    effort: u8[..16] = "",
    mode: i64 = 0,
    confirmation_sec: i64 = 1800,
    approval_circuit: approvals::Circuit = approvals::Circuit { .. },
    documents: bool = false,
    denies: u8[..4096] = "",
    allows: u8[..4096] = "",
    session_rules: u8[..16384] = "",
    replies: channel::ByteChannel = channel::ByteChannel { id: 0 },
    controls: channel::ByteChannel = channel::ByteChannel { id: 0 },
    active: bool = false,
    maintenance: i64 = 0,
    thread: i64 = 0,
    cancel: sync::CancelToken = sync::CancelToken { .. },
    request_id: u8[..4096] = "",
    prompt_id: u8[..4096] = "",
    observation: Observation = Observation { .. },
    prompt_active: bool = false,
    boundary_seq: i64 = -1,
    local_success: bool = false,
    engineering: i64 = 4,
    grants: i64 = 0,
    discard_grants: bool = false,
    replay: bool = false,
    pending: u8[..128] = "",
    language: u8[..32] = "",
    start_ms: i64 = 0,
    started: i64 = 0,
    watchdog: i64 = 0,
    done: sync::CancelToken = sync::CancelToken { .. },
    expired: sync::CancelToken = sync::CancelToken { .. },
    // WebSocket notifications must follow the connection that opened or
    // resumed this session. Stdio keeps this at zero.
    connection: i64 = 0,
}

struct SuggestionSlot {
    thread: i64 = 0,
    owner: i64 = -1,
    epoch: i64 = 0,
    generation: i64 = -1,
    is_title: bool = false,
    explicit: bool = false,
    cancel: sync::CancelToken = sync::CancelToken { .. },
}

struct HistorySlot {
    thread: i64 = 0,
    owner: i64 = -1,
    target: u8[..128] = "",
}

struct Queued {
    owner: i64,
    connection: i64 = 0,
    client: wire::Client = wire::Client { .. },
    urgent: bool = false,
    invalidated: bool = false,
    start: i64,
    id_size: i64,
    text_size: i64,
    frame_size: i64,
}

struct Receipt {
    sequence: i64,
    owner: i64,
    prompt: u8[..4096] = "",
    stop: u8[..64] = "",
    detail: u8[..4096] = "",
    kind: u8[..256] = "",
}

struct Launch { run: agent::Run, job: agent::Submission, media: bool = false }

struct SideSlot {
    lane: btw::Lane = btw::Lane { .. },
    thread: i64 = 0,
    cancel: sync::CancelToken = sync::CancelToken { .. },
}

root struct Server {
    client: wire::Client = wire::Client { .. },
    default_yolo: bool = true,
    side_owner: i64 = -1,
    side: SideSlot[>..] = [],
    starts: Launch[>..] = [],
    trace: u8[..4096] = "",
    governance: governance::Rules = governance::Rules { .. },
    workflows: workflow::Run[>..] = [],
    repeats: recurring::Job[>..] = [],
    repeat_serial: i64 = 0,
    worker_definitions: workers::Registration[>..] = [],
    plugins: plugin::Scope = plugin::Scope { .. },
    surfaces: plugin::Surface[>..] = [],
    plugin_leases: u64[>..] = [],
    queue: Queued[>..] = [],
    queue_bytes: u8[>..] = [],
    receipts: Receipt[>..] = [],
    task_views: taskview::State[>..] = [],
    receipt_count: i64 = 0,
    status_threads: i64[32] = [0; 32],
    registry_threads: i64[4] = [0; 4],
    history: HistorySlot[8] = [HistorySlot { .. }; 8],
    suggestions: SuggestionSlot[8] = [SuggestionSlot { .. }; 8],
    extraction: retention_host::Slot[16] = [retention_host::Slot { .. }; 16],
    extraction_serial: i64 = 0,
    catalog_owner: i64 = -1,
    switched_model: i64 = -1,
    discovering: i64 = 0,
    reader_done: bool = false,
    running: i64 = 0,
    searching: i64 = 0,
    index_thread: i64 = 0,
    catalog_thread: i64 = 0,
    search: channel::Channel<agent::SearchJob> = channel::Channel<agent::SearchJob> { id: 0 },
    remote: u8[>..] = [],
    wikis: wiki::Publication[>..] = [],
    opening: i64 = 0,
    groups: ConnectorSet[>..] = [],
    peers: connector::Declaration[>..] = [],
    workspace: u8[..4096] = "",
    state: u8[..4096] = "",
    sessions: Session[>..] = [],
    disable_web_search: bool = false,
    tool_filter: tools::ToolFilter = tools::ToolFilter { .. },
    max_turns: i64 = 0,
    unattended: bool = false,
    requires_unattended: bool = false,
    continuation: bool = true,
    budget_ms: i64 = 840000,
    engineering: i64 = 1,
    effort: u8[..16] = "",
    result_file: u8[..4096] = "",
    documents: bool = false,
    timeout_sec: i64 = 1800,
}

fn requirements_file_allows_yolo(file: const u8[:]) -> bool {
    if stat_kind(file, false) == 0 { return true; }
    var source: u8[>..] = [];
    if !store::read_bounded(file, 1048576, source) || !unicode::valid_utf8(source) { return false; }
    var doc = toml::Doc { .. };
    if !toml::parse(source, doc) { return false; }
    let pin, set = toml::get_bool(doc, "ui.disable_bypass_permissions_mode");
    let legacy, present = toml::get_bool(doc, "ui.yolo");
    return !(set && pin) && !(present && !legacy);
}

fn requirements_allow_yolo() -> bool {
    let home = store::product_home();
    if !requirements_file_allows_yolo(config::join_path(home, "requirements.toml")) { return false; }
    var platform: u8[>..] = [];
    if host_os(platform) && platform[..] != "windows" {
        if !requirements_file_allows_yolo("/etc/grok/requirements.toml") { return false; }
    }
    return true;
}

fn send_result(id: const u8[:], data: const u8[:]) {
    wire::emit(str("{\"jsonrpc\":\"2.0\",\"id\":", id, ",\"result\":", data, "}"), id);
}

fn failure(id: const u8[:], code: i64, message: const u8[:], detail: const u8[:] = "") {
    var data = str("{\"jsonrpc\":\"2.0\",\"id\":", id, ",\"error\":{\"code\":", code, ",\"message\":", value::quoted(message)[..]);
    if detail.len > 0 { format(data, ",\"data\":", value::quoted(detail)[..]); }
    wire::emit(str(data[..], "}}"), id);
}

fn failure_object(id: const u8[:], code: i64, message: const u8[:], detail: const u8[:]) {
    var data = str("{\"jsonrpc\":\"2.0\",\"id\":", id, ",\"error\":{\"code\":", code,
        ",\"message\":", value::quoted(message)[..]);
    if detail.len > 0 { format(data, ",\"data\":", detail); }
    wire::emit(str(data[..], "}}"), id);
}

fn invalid(id: const u8[:], detail: const u8[:]) {
    failure(id, -32602, "Invalid params", detail);
}

fn notify(method: const u8[:], data: const u8[:]) {
    var packet = str("{\"jsonrpc\":\"2.0\",\"method\":\"", method, "\",\"params\":", data, "}");
    // Synchronous request-side notifications belong to the request's
    // connection. Async session notifications use notify_for below.
    wire::emit_for(wire::incoming, packet[..]);
}

fn notify_for(generation: i64, method: const u8[:], data: const u8[:]) {
    wire::emit_for(generation, str("{\"jsonrpc\":\"2.0\",\"method\":\"", method, "\",\"params\":", data, "}"));
}

fn update(session: const Session&, data: const u8[:], timeout: const u8[:] = "", extension: bool = false, current: bool = true, background: bool = false) {
    var params = str("{\"sessionId\":\"", session.id[..], "\",\"update\":", data, ",\"_meta\":{\"agentTimestampMs\":", time_ns() / 1000000);
    if background { params.append(",\"subagentBackground\":true"); }
    if session.replay { params.append(",\"isReplay\":true"); }
    if session.active && current {
        if session.prompt_id.len > 0 { format(params, ",\"promptId\":", value::quoted(session.prompt_id)[..]); }
        format(params, ",\"turnStartMs\":", session.start_ms);
        if session.language.len > 0 { format(params, ",\"outputLanguage\":", value::quoted(session.language)[..]); }
    }
    if timeout.len != 0 { format(params, ",\"aster/confirmationTimedOut\":", timeout); }
    params.append("}}");
    notify_for(session.connection, if extension { "_aster/session_notification" } else { "session/update" }, params[..]);
}

fn text_update(session: const Session&, kind: const u8[:], text: const u8[:]) {
    update(session, str("{\"sessionUpdate\":\"", kind, "\",\"content\":{\"type\":\"text\",\"text\":", value::quoted(text)[..], "}}"));
}

fn title_update(session: const Session&, title: const u8[:]) {
    if title.len == 0 { return; }
    notify_for(session.connection, "_aster/session_notification", str("{\"sessionId\":\"", session.id[..],
        "\",\"update\":{\"sessionUpdate\":\"session_summary_generated\",\"session_summary\":",
        value::quoted(title)[..], "},\"_meta\":{}}"));
}

fn mode_id(mode: i64) -> const u8[:] {
    if mode == 3 { return "yolo"; }
    if mode == 2 { return "auto"; }
    if mode == 1 { return "plan"; }
    return "default";
}

fn mode_code(name: const u8[:]) -> i64 {
    let normalized = permissions::lowercase(trim(name));
    for i in 4 { if mode_id(i) == normalized[..] { return i; } }
    return -1;
}

fn posture(meta: json::Node?, fallback: i64) -> i64 {
    if json::member(meta, "permissionPosture") {
        for field in ["autoMode", "yoloMode"] {
            let _, ok = json::as_bool(json::member(meta, field));
            if json::member(meta, field) && !ok { return -1; }
        }
        return mode_code(value::text(meta, "permissionPosture"));
    }
    if json::member(meta, "yoloMode") || json::member(meta, "autoMode") {
        let yolo, valid_y = json::as_bool(json::member(meta, "yoloMode"));
        let auto, valid_a = json::as_bool(json::member(meta, "autoMode"));
        if (!valid_a && json::member(meta, "autoMode")) || (!valid_y && json::member(meta, "yoloMode")) { return -1; }
        if yolo { return 3; }
        if auto { return 2; }
        return 0;
    }
    return fallback;
}

fn timing(meta: json::Node?, key: const u8[:], fallback: i64) -> i64 {
    let val = json::member(meta, key);
    guard val else { return fallback; }
    match val.val {
        Null => { return 0; },
        Int x => { return x.v; },
        _ => { return -1; },
    }
}

// Session totals include detached child, title and memory inference.
// Synchronous children already belong to the parent turn's receipt.
fn background_usage(s: Session&, configured: const u8[:], usage: const agent::Usage&) {
    if s.id.len == 0 || usage.calls == 0 { return; }
    agent::accumulate(s.usage, usage);
    agent::accumulate(s.background, usage);
    flush_background(s, configured);
}

// Only the ACP event loop mutates this queue. A foreground worker owns its
// snapshot until its terminal event. Do not race or fold a background call
// into the next prompt's response. A deleted session must stay deleted.
fn flush_background(s: Session&, configured: const u8[:]) {
    if s.active || s.background.calls == 0 || s.id.len == 0 { return; }
    let delta = s.background;
    s.background = agent::Usage { .. };
    if !snapshot::background(configured, s.workspace, s.directory, s.id, delta) {
        s.usage.incomplete = true;
        write_stderr("Cannot persist background model usage\n");
    }
}

fn find_session(server: const Server&, id: const u8[:]) -> i64 {
    for s, i in server.sessions { if s.id.len > 0 && s.id[..] == id { return i; } }
    return -1;
}

fn clear_side(server: Server&, owner: i64) {
    for job, i in server.side {
        if job.thread != 0 { sync::cancel_token_cancel(job.cancel); }
        server.side[i].lane = btw::Lane { .. };
    }
    server.side_owner = owner;
}

fn cancel_active(session: Session&) {
    if !session.active { return; }
    sync::cancel_token_cancel(session.cancel);
    taskhost::cancel_turn(session.family, session.epoch);
}

fn initialize(server: Server&, cat: const config::Catalog&, id: const u8[:], params: json::Node?) {
    let began = clock_ns();
    if cat.error.len > 0 { failure(id, -32603, cat.error); return; }
    if value::number(params, "protocolVersion") < 1 { invalid(id, "Expected a positive protocol version"); return; }
    let advertised = json::member(params, "_meta");
    let side_questions = json::member(advertised, "aster/btw");
    let accepts_btw, btw_valid = json::as_bool(side_questions);
    if side_questions && !btw_valid { invalid(id, "aster/btw must be a boolean"); return; }
    let markdown = json::member(advertised, "aster/terminalMarkdown");
    let enabled, valid = json::as_bool(markdown);
    if markdown && !valid { invalid(id, "aster/terminalMarkdown must be a boolean"); return; }
    var allow: u8[>..] = [];
    var deny: u8[>..] = [];
    if !permissions::decode(json::member(params, "_meta"), allow, deny) {
        invalid(id, "permissionRules must contain arrays of valid non-empty rules");
        return;
    }
    let discovery = json::member(json::member(params, "_meta"), "aster/modelDiscovery");
    let discover, ok = json::as_bool(discovery);
    if discovery && !ok { invalid(id, "aster/modelDiscovery must be a boolean"); return; }
    server.client.denies.clear();
    server.client.denies.append(deny[..]);
    server.client.allows.clear();
    server.client.allows.append(allow[..]);
    let fs = json::member(json::member(params, "clientCapabilities"), "fs");
    server.client.read_files = value::flag(fs, "readTextFile");
    server.client.write_files = value::flag(fs, "writeTextFile");
    server.client.per_turn = value::flag(advertised, "aster/computerUsePerTurn");
    server.client.computer = server.client.per_turn || value::flag(advertised, "aster/computerUse");
    server.client.local_approval = server.client.per_turn && value::flag(advertised, "aster/computerUseLocalApproval");
    server.client.model_discovery = discover;
    server.client.refresh = discover;
    server.client.terminal_markdown = enabled;
    server.client.english_ui = value::flag(json::member(params, "_meta"), "aster/englishUi");
    server.client.initialized = true;
    if wire::enabled {
        phases::finish(server.trace, "initialize", began);
        send_result(id, shellrpc::initialize(cat, server.workspace, server.effort));
        return;
    }
    var result = str("""{"protocolVersion":1,"agentInfo":{"name":"aster-acp","version":""");
    json::format_string(result, ACP_VERSION);
    result.append("""},"agentCapabilities":{"loadSession":true,"promptCapabilities":{"image":true,"audio":false,"embeddedContext":false},"mcpCapabilities":{"http":false,"sse":false},"sessionCapabilities":{},"auth":{}},"authMethods":[],"_meta":{"grokShell":false,"asterCode":true,"sessionModelSelection":true,"sessionResumeModelSelection":true,"agentVersion":""");
    json::format_string(result, ACP_VERSION);
    result.append(",\"cancelRewind\":false,\"sessionRecap\":false,\"aster/sessionPrefixFork\":true,\"aster/scopeTree\":true,\"feedbackTraceOffer\":false");
    if accepts_btw { result.append(",\"aster/btw\":true"); }
    config::feature_meta(result);
    format(result, ",\"openModelConfig\":", cat.first_run, ",\"aster\":{\"workspaceMcp\":", mcp::admission(server.workspace, cat)[..],
        ",\"withheldBlocks\":", config::withheld_blocks(cat.withheld)[..], ",\"droppedDirs\":[", cat.dropped[..], "]}");
    format(result, ",\"availableCommands\":", commands::global()[..], ",\"configuredMcpServers\":", mcp::configured_names(cat)[..]);
    format(result, ",\"currentWorkingDirectory\":", value::quoted(server.workspace)[..], ",\"modelState\":", config::state(cat, cat.current, server.effort)[..], "}}");
    phases::finish(server.trace, "initialize", began);
    send_result(id, result);
}

fn config_options(cat: const config::Catalog&, selected: i64) -> u8[>..] {
    var out = str("[{\"id\":\"model\",\"name\":\"Model\",\"category\":\"model\",\"type\":\"select\",\"currentValue\":");
    json::format_string(out, config::model_id(cat, selected));
    out.append(",\"options\":[");
    var first = true;
    for i in cat.models.len {
        if config::visible(cat, i) {
            if !first { out.push(','); }
            first = false;
            let label = value::quoted(config::model_id(cat, i));
            format(out, "{\"value\":", label[..], ",\"name\":", value::quoted(config::model_label(cat, i))[..], "}");
        }
    }
    out.append("]}]");
    return out;
}

// Keep startup diagnostics out of the JSON-RPC stream. Only log the
// selected model identifier and the admitted command tool.
fn record_session(model: const u8[:], host: const tools::HostFeatures&, mode: i64) {
    var filter: u8[>..] = [];
    if env("ASTER_LOG_FILE", filter) && (filter[..] == "0" || filter[..] == "off" || filter[..] == "false") { return; }
    var dir: u8[>..] = [];
    if !env("ASTER_LOG_DIR", dir) {
        let home = store::product_home();
        if !store::private_dir(home) { return; }
        dir = config::join_path(home, "logs");
    }
    if dir.len == 0 || !store::private_dir(dir) { return; }
    let day = max(0, time::now_unix()) / 86400;
    let file = config::join_path(dir, str("aster-acp.", day, ".log"));
    let tool = if mode != 1 && tools::permitted(host, "bash") { "bash" } else { "none" };
    let line = str("acp session ready command_tool=", tool, " model=", value::quoted(model)[..], "\n");
    let kind = stat_kind(file, false);
    if kind == 0 { store::publish_new(file, line); }
    else if kind == 1 && stat_size(file, false) <= 16777216 - line.len { append_file(file, line); }
}

fn open_session(server: Server&, cat: const config::Catalog&, id: const u8[:], params: json::Node?, load: bool, ready: i64 = -1) {
    if wire::enabled && !load && !shellrpc::authorized() {
        failure(id, -32000, "Authentication required", "no auth method id provided");
        return;
    }
    let request_start = clock_ns();
    let cwd_arg = value::text(params, "cwd");
    if server.plugins.handle != 0 && !plugin::workspace_ok(server.plugins, cwd_arg) {
        if load { failure(id, -32002, "Resource not found"); }
        else { invalid(id, "native plugin workspace is not admitted"); }
        return;
    }
    if !plugin::matches(server.plugins, server.surfaces, params) {
        invalid(id, "plugin selection mismatch or unbound Tool/MCP entries");
        return;
    }
    var resolved: u8[>..] = [];
    if cwd_arg.len == 0 || cwd_arg.len > 4096 || !config::clean(cwd_arg) || !realpath(cwd_arg, resolved) || resolved.len > 3800 || !is_dir(resolved) {
        invalid(id, "Invalid session workspace");
        return;
    }
    let meta = json::member(params, "_meta");
    if harness(meta) < 0 { invalid(id, "asterHarness.components is not an admitted assemble"); return; }
    let target = value::text(meta, "aster/newSessionId");
    if json::member(meta, "aster/newSessionId") {
        let requested, valid = uuid::parse(target);
        var canonical: u8[>..] = [];
        uuid::format(requested, canonical);
        if load || !valid || canonical[..] != target {
            invalid(id, "A new session id must be a canonical UUID on session/new");
            return;
        }
    }
    let session_kind = value::text(meta, "sessionKind");
    if !load && json::member(meta, "sessionKind") && session_kind != "interactive" && session_kind != "headless" {
        invalid(id, "unsupported session kind");
        return;
    }
    let core_start = clock_ns();
    var s = Session { .. };
    if wire::enabled {
        s.connection = if wire::incoming > 0 { wire::incoming } else { wire::request_generation(id) };
    }
    s.engineering = if server.unattended { server.engineering } else { engineering::selection(meta, 4) };
    if s.engineering < 0 { invalid(id, "Invalid asterEngineering selection"); return; }
    s.denies.append(server.client.denies[..]);
    s.allows.append(server.client.allows[..]);
    s.client_workspace.append(cwd_arg);
    s.workspace.append(resolved[..]);
    if server.unattended {
        if resolved[..] != server.workspace[..] { invalid(id, "Unattended workspace must match launch directory"); return; }
        s.state.append(server.state[..]);
    } else { s.state.append(config::join_path(resolved, ".aster")); }
    let host = json::member(meta, "asterHost");
    let tag = trim(value::text(host, "outputLanguage"));
    if agent::valid_output_language(tag) { s.language.append(tag); }
    let role = value::text(host, "role");
    if role.len > s.role.cap { invalid(id, "Host role is too long"); return; }
    s.role.append(role);
    for field in ["sessionLoops", "sessionWorkflows", "mediaTools", "userDefinitions", "workspaceMemorySearch", "workspaceWikiSearch", "sourceReview", "officeTools", "userBrowserPane", "scheduledTaskDraft"] {
        let _, ok = json::as_bool(json::member(host, field));
        if json::member(host, field) && !ok { invalid(id, "Host capability flags must be boolean"); return; }
    }
    let completion = value::text(host, "completionPolicy");
    let attestation = value::text(host, "completionAttestation");
    if (json::member(host, "completionPolicy") && completion != "advisory" && completion != "contract_enforced") ||
       (json::member(host, "completionAttestation") && attestation != "disk_content") {
        invalid(id, "Invalid host completion policy or attestation"); return;
    }
    s.host.disable_web_search = server.disable_web_search;
    s.host.selection = server.tool_filter;
    s.host.strict = completion == "contract_enforced" || contract::applies(cat.suites, resolved);
    s.host.disk = attestation == "disk_content";
    s.source_review = value::flag(host, "sourceReview");
    let interactive = !s.source_review && !server.unattended && server.client.terminal_markdown && session_kind != "headless";
    s.use_definitions = interactive && value::flag(host, "userDefinitions");
    s.generation = interactive && value::flag(host, "mediaTools");
    s.session_workflows = interactive && value::flag(host, "sessionWorkflows");
    s.session_loops = interactive && value::flag(host, "sessionLoops");
    s.host.computer = policy::desktop_capability(server.client.computer, server.client.per_turn, false, !server.unattended, s.source_review);
    s.documents = server.documents || value::flag(meta, "asterStudioDocuments");
    if !s.source_review {
        s.host.office = value::flag(host, "officeTools");
        s.host.scheduled_task_draft = !server.unattended && session_kind != "headless" && value::flag(host, "scheduledTaskDraft");
        s.host.semantic = cat.semantic && !permissions::restricted(s.denies, "read") && !permissions::matches(s.denies, "search", true);
        s.host.memory = s.documents && value::flag(host, "workspaceMemorySearch");
        s.host.wiki = s.documents && value::flag(host, "workspaceWikiSearch");
        let published = value::text(json::member(host, "assets"), "wiki");
        if published.len > 0 && published.len <= s.wiki_root.cap && config::clean(published) && wiki::bound(published, resolved) {
            s.wiki_root.append(published);
            s.host.published = true;
        }
    }
    s.confirmation_sec = timing(meta, "aster/confirmationTimeoutSecs", server.timeout_sec);
    s.mode = posture(meta, if server.unattended || (server.default_yolo && requirements_allow_yolo()) { 3 } else { 0 });
    if s.mode < 0 || s.confirmation_sec < 0 { invalid(id, "Invalid permission posture or timeout"); return; }
    if s.mode == 3 && !server.unattended && !requirements_allow_yolo() {
        invalid(id, "YOLO permission posture is disabled by requirements"); return;
    }
    s.model = if server.switched_model >= 0 { server.switched_model } else { cat.current };
    if !load { s.effort = server.effort; }
    if !config::effort_meta(s.effort, meta) { invalid(id, "Unsupported reasoning effort"); return; }
    let selection = value::text(meta, if load { "aster/sessionModelId" } else { "aster/modelId" });
    if selection.len > 0 || (!load && json::member(meta, "aster/modelId")) {
        s.model = config::lookup(cat, selection);
        if !load && s.model < 0 { invalid(id, "Unknown aster/modelId"); return; }
    }
    if s.model < 0 { invalid(id, "Requested model unavailable"); return; }
    var dir: u8[>..] = [];
    var history: u8[>..] = [];
    var existing = -1;
    var active_goal = false;
    var initial_scopes: u8[>..] = [];
    phases::finish(server.trace, "core_agent", core_start, "", "", str("reused=", server.sessions.len > 0));
    let build_start = clock_ns();
    if load {
        let requested = value::text(params, "sessionId");
        if !store::valid_id(requested) { invalid(id, "Invalid session ID"); return; }
        existing = find_session(server, requested);
        if existing >= 0 && (server.sessions[existing].active || server.sessions[existing].family.children.len > 0) { invalid(id, "Session is busy"); return; }
        s.id.append(requested);
        var previous: u8[>..] = [];
        let located = store::locate(s.state, s.workspace, requested, dir);
        if wire::enabled {
            if !located {
                wire::emit(str("{\"jsonrpc\":\"2.0\",\"id\":", id,
                    ""","error":{"code":-32603,"message":"Path not found.","data":{"detail":"No such file or directory (os error 2)","code":"FS_NOT_FOUND"}}}"""), id);
                return;
            }
            if !shellrpc::authorized() {
                failure(id, -32000, "Authentication required", "no auth method id provided");
                return;
            }
        }
        if !located || !store::load(s.state, dir, s.workspace, requested, history, previous, cat.sessions_dir) {
            failure(id, -32603, "Could not load session", "snapshot store is missing or the snapshot failed validation");
            return;
        }
        var checked_goal: u8[>..] = [];
        var facts = effects::Journal { .. };
        let problem = effects::inspect(facts, dir, requested);
        let damaged = problem == effects::INVALID;
        if !damaged && (problem.len > 0 || !goal::inspected_state(facts, s.workspace, checked_goal, s.engineering)) {
            failure(id, -32603, "Could not load session", "invalid session goal");
            return;
        }
        if !server.unattended && !snapshot::verify_usage(cat.sessions_dir, s.workspace, dir, requested, s.usage) {
            failure(id, -32603, "Could not load session", "invalid session source binding");
            return;
        }
        if !damaged {
            var table: json::Node[>..] = [];
            var strings: u8[>..] = [];
            let state, err = json::parse(checked_goal, table, strings);
            active_goal = err.len == 0 && value::text(state, "tick") == "advance";
        }
        let saved = config::lookup(cat, previous);
        if selection.len == 0 && saved >= 0 { s.model = saved; }
        let issue = config::window_error(cat.models[s.model]);
        if issue.len > 0 { invalid(id, issue); return; }
        if !damaged && !configure_peers(server, cat, s, params, id, true, ready) { return; }
        let turns, count = commands::counts(history);
        s.turns = if damaged { turns } else { facts.turn };
        s.messages = count;
        s.measured_context = !damaged && facts.last_context >= 0;
        s.used = if s.measured_context { facts.last_context } else { 0 };
        s.replay = true;
        if !damaged && !replay_source(s, facts) {
            s.replay = false;
            failure(id, -32603, "Could not load session", "invalid session transcript");
            return;
        }
        if !damaged && facts.has_scope_events {
            var projection = scopetree::Tree { .. };
            if !scopetree::refresh(facts, projection) { failure(id, -32603, "Invalid session scopes"); return; }
            initial_scopes.append(scopetree::snapshot_json(projection, config::window(cat.models[s.model])));
        }
        let saved_plan = checklist::restore(dir);
        if saved_plan.len > 0 { update(s, saved_plan); }
        let lifecycle = children::replay(dir, s.workspace, s.id);
        for entry in split(lifecycle[..], '\n') {
            if entry.len > 0 {
                taskview::observe(server.task_views, s.id, entry);
                update(s, entry, "", true);
            }
        }
        s.replay = false;
    } else {
        let issue = config::window_error(cat.models[s.model]);
        if issue.len > 0 { invalid(id, issue); return; }
        if !configure_peers(server, cat, s, params, id, false, ready) { return; }
        if target.len > 0 {
            if find_session(server, target) >= 0 || history_booking(server, target) ||
               !store::unused_target(s.state, target) ||
               stat_kind(store::snapshot_path(store::snapshot_root(cat.sessions_dir), target), false) != 0 {
                invalid(id, "Session id already exists or is unavailable");
                return;
            }
            s.id.append(target);
        } else { s.id.append(store::unique()); }
        if !store::create(s.state, s.workspace, s.id, config::model_id(cat, s.model), dir, session_kind) ||
            (!server.unattended && !standing::bootstrap(dir, s.id, s.workspace, s.denies, s.mode, s.host, s.engineering)) ||
            (!server.unattended && !snapshot::create(cat.sessions_dir, s.workspace, s.id, config::model_id(cat, s.model), config::window(cat.models[s.model]))) {
            failure(id, -32603, "Could not create a private session folder");
            return;
        }
    }
    if dir.len > s.directory.cap { invalid(id, "Workspace path is too long"); return; }
    s.directory.append(dir[..]);
    if existing < 0 {
        server.sessions.push(s);
    } else {
        s.epoch = server.sessions[existing].epoch + 1;
        breaker::dispose(server.sessions[existing].circuit);
        server.sessions[existing] = s;
    }
    let embedding_start = clock_ns();
    if !s.source_review && !permissions::matches(s.denies, "read", true) && !permissions::matches(s.denies, "search", true) {
        if server.search.id == 0 {
            server.search = channel::open<agent::SearchJob>(16, 32768);
            var index_root: u8[..4096] = "";
            if server.unattended {
                let indexes = config::join_path(server.state, "indexes");
                let owner = config::join_path(indexes, retrieval::digest(s.workspace)[7..]);
                if !store::private_dir(indexes) || !store::private_dir(owner) {
                    channel::close(server.search);
                    channel::release(server.search);
                    server.search.id = 0;
                    failure(id, -32603, "Private index directory unavailable");
                    return;
                }
                index_root.append(config::join_path(owner, "index"));
            }
            server.index_thread = thread_spawn(retrieval::worker, server.search, cat.semantic, index_root, server.trace);
        }
        channel::try_send(server.search, agent::SearchJob { queued: clock_ns(), workspace: s.workspace, session: s.id, .. });
    }
    phases::finish(server.trace, "session_embedding", embedding_start, s.id, "", str("enabled=", cat.semantic));
    phases::finish(server.trace, "core_session_build", build_start, s.id);
    phases::finish(server.trace, "core_session", core_start, s.id);
    var result = str("{");
    if !load { format(result, "\"sessionId\":\"", s.id[..], "\","); }
    if wire::enabled {
        let model = value::quoted(config::model_id(cat, s.model));
        let options = config_options(cat, s.model);
        let dir_name = value::quoted(s.workspace);
        let root = shellrpc::git_root(s.workspace);
        let repository = if root.len > 0 { value::quoted(root) } else { str("null") };
        format(result, "\"models\":", config::state(cat, s.model, s.effort)[..], ",\"configOptions\":", options[..],
            ",\"_meta\":{\"currentWorkingDirectory\":", dir_name[..],
            ",\"codebaseIndexed\":[],\"isGitRepo\":", root.len > 0, ",\"gitRoot\":", repository[..],
            ",\"showNonGitWarning\":false,\"feedbackEnabled\":true,\"aster/sessionConfig\":{\"options\":", options[..],
            "},\"aster/sessionDetail\":{\"sessionId\":", value::quoted(s.id)[..],
            ",\"kind\":\"build\",\"cwd\":", dir_name[..], ",\"currentModelId\":", model[..], "}}}");
    } else {
        if load {
            var log = effects::Journal { .. };
            let error = effects::open(log, s.directory, s.id);
            defer effects::close(log);
            if log.engineering.len > 0 {
                for code in 1..5 {
                    if engineering::digest(code)[..] == log.engineering[..] {
                        s.engineering = code;
                        server.sessions[if existing < 0 { server.sessions.len - 1 } else { existing }].engineering = code;
                    }
                }
            }
            let ids = effects::unresolved(log);
            let clear = error.len == 0 && ids[..] == "[]" && !server.unattended;
            let resumable = clear && transcript::can_resume(log);
            format(result, "\"_meta\":{\"interruptedTurnUnresolvedTool\":", ids[..] != "[]" || error.len > 0,
                ",\"interruptedTurnResumable\":", resumable,
                ",\"activeGoalResumable\":", clear && active_goal && (!log.resumable || resumable),
                ",\"unresolvedObligationIds\":", ids[..]);
            if error.len > 0 { format(result, ",\"recoveryError\":", value::quoted(error)[..]); }
            format(result, ",\"mcpServers\":", mcp_meta_for(server, s));
            result.append("},");
        }
        if !load {
            result.append("\"_meta\":{\"mcpServers\":");
            result.append(mcp_meta_for(server, s));
            result.append("},");
        }
        format(result, "\"modes\":{\"currentModeId\":\"", mode_id(s.mode), "\",\"availableModes\":[");
        result.append("""{"id":"default","name":"Normal","description":"Allow workspace reads; ask before changes and commands; host execution requires approval"},""");
        result.append("""{"id":"plan","name":"Plan","description":"Read and plan without workspace writes"},""");
        // Preserve the protocol's mode label. The built-in runner is always host
        // execution and still requires the host grant in this posture.
        result.append("""{"id":"auto","name":"Auto","description":"Allow workspace edits and sandboxed commands; host execution and network grants require approval"},""");
        result.append("""{"id":"yolo","name":"YOLO","description":"Run local commands on the host without sandboxing or approval prompts; explicit tool denies still apply"}]}""");
        format(result, ",\"models\":", config::state(cat, s.model, s.effort)[..], ",\"configOptions\":", config_options(cat, s.model)[..], "}");
    }
    server.catalog_owner = if existing < 0 { server.sessions.len - 1 } else { existing };
    clear_side(server, server.catalog_owner);
    server.client.refresh = true;
    phases::finish(server.trace, if load { "load_session" } else { "new_session" }, request_start, s.id);
    send_result(id, result);
    if interactive { record_session(config::model_id(cat, s.model), s.host, s.mode); }
    if wire::enabled { return; }
    if initial_scopes.len > 0 {
        notify("_aster/session/scope_tree/update", str("{\"sessionId\":", value::quoted(s.id)[..], ",\"scopeTree\":", initial_scopes[..], "}"));
    }
    if load && server.client.terminal_markdown { title_update(s, titles::read(s.directory)); }
    update(s, str("{\"sessionUpdate\":\"available_commands_update\",\"availableCommands\":", commands::session(s.session_loops, s.session_workflows, s.generation)[..], "}"));
    notify("_aster/session/tooling/update", commands::tooling(s.id, s.mode, "", offers(server, s), s.host));
    notify("_aster/session_notification", str("{\"sessionId\":\"", s.id[..], "\",\"update\":{\"sessionUpdate\":\"model_info\",\"sessionTotalTokens\":", s.usage.input + s.usage.output, "},\"_meta\":{}}"));
}
