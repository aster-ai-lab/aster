namespace sdk;
import std;
import aster_web.circuit;
import aster_core;
import os;
import json;
import channel;
import sync;
import aster_schema;
import aster_packages;
import .direct;
import .controls;
import .extensions;
import .traces;
import .queue;

struct Session {
    circuit: breaker::Scope = breaker::Scope { .. },
    family: taskhost::Family = taskhost::Family { .. },
    session: u8[..128] = "",
    directory: u8[..4096] = "",
    mode: i64 = 0,
    package_context: packages::Context = packages::Context { .. },
    host: tools::HostFeatures = tools::HostFeatures { .. },
    cancel: sync::CancelToken = sync::CancelToken { .. },
    replies: channel::ByteChannel = channel::ByteChannel { id: 0 },
    controls: channel::ByteChannel = channel::ByteChannel { id: 0 },
    grants: i64 = 0,
    active: bool = false,
    closed: bool = false,
    thread: i64 = -1,
    epoch: i64 = 0,
    control: runctl::Snapshot = runctl::Snapshot { .. },
    limits: runview::Limits = runview::Limits { .. },
    budget: governance::Handler = governance::Handler { .. },
    lanes: lanes::Settings = lanes::Settings { .. },
    generating: bool = false,
    priority: i64 = workqueue::INTERACTIVE,
    admission: sync::CancelToken = sync::CancelToken { .. },
    admitted: bool = false,
    middleware: workqueue::Middleware = workqueue::Middleware { .. },
    prompt: u8[..128] = "",
    pending: u8[..128] = "",
    totals: agent::Usage = agent::Usage { .. },
    background: agent::Usage = agent::Usage { .. },
    last: agent::Usage = agent::Usage { .. },
}

root struct Agent {
    workspace: u8[..4096] = "",
    model: config::Model = config::Model { .. },
    provider: config::Provider = config::Provider { .. },
    model_id: u8[..1281] = "",
    sessions_dir: u8[..4096] = "",
    memory_dir: u8[>..] = [],
    headless: config::Headless = config::Headless { .. },
    memory: config::MemoryOptions = config::MemoryOptions { .. },
    skills: u8[>..] = [],
    local_skills: u8[>..] = [],
    suites: contract::Suite[>..] = [],
    connectors: connector::Declaration[>..] = [],
    max_tool_rounds: i64 = 0,
    observation_entries: i64 = config::DEFAULT_OBSERVATION_ENTRIES,
    semantic: bool = false,
    search: channel::Channel<agent::SearchJob> = channel::Channel<agent::SearchJob> { id: 0 },
    index_thread: i64 = -1,
    sessions: Session[>..] = [],
    registries: hostext::Registry[>..] = [],
    hooks: governance::Registration[>..] = [],
    workers: workers::Registration[>..] = [],
    external: lanes::Pending[>..] = [],
    scheduler: workqueue::Stats = workqueue::Stats { .. },
    pool: modelpool::Pool = modelpool::Pool { .. },
    waiting: workqueue::Ticket[>..] = [],
    receipts: runctl::Receipt[>..] = [],
    views: runview::Run[>..] = [],
    deferred_updates: Update[>..] = [],
    deferred_position: i64 = 0,
    blocks: runview::Block[>..] = [],
    active_calls: runview::Call[>..] = [],
    confirmations: runview::Pending[>..] = [],
    tasks: taskview::State[>..] = [],
    extraction: retention_host::Slot[16] = [retention_host::Slot { .. }; 16],
    serial: i64 = 0,
    active: i64 = 0,
    closed: bool = false,
}

fn create(app: Agent&, workspace: const u8[:], config_file: const u8[:] = "", model: const u8[:] = "") -> bool {
    if app.closed || app.workspace.len > 0 || workspace.len == 0 || !config::clean(workspace) { return false; }
    var dir: u8[>..] = [];
    if !realpath(workspace, dir) || dir.len > 4000 || !is_dir(dir) { return false; }
    var overlays: u8[][>..] = [];
    var cat = config::Catalog { .. };
    config::load(cat, dir, config_file, overlays);
    if cat.error.len > 0 { return false; }
    config::select_default(cat);
    let selected = if model.len > 0 { config::lookup(cat, model) } else { cat.current };
    if selected < 0 || config::window_error(cat.models[selected])[..].len > 0 { return false; }
    if !modelpool::init(app.pool) { return false; }
    app.model = cat.models[selected];
    app.model.context = config::window(app.model);
    app.provider = cat.providers[app.model.provider];
    app.model_id.append(config::model_id(cat, selected));
    app.sessions_dir = cat.sessions_dir;
    app.headless = cat.headless;
    app.memory = cat.memory;
    app.memory_dir.append(memory::directory(cat.memory_dir, dir));
    app.skills.append(cat.skill_dirs[..]);
    app.local_skills.append(cat.local_skills[..]);
    for item in cat.suites { app.suites.push(copy(item)); }
    for peer in cat.connectors { app.connectors.push(copy(peer)); }
    app.max_tool_rounds = cat.max_tool_rounds;
    app.observation_entries = cat.observation_entries;
    app.semantic = cat.semantic;
    app.workspace.append(dir);
    qlimit<agent::Event>(128);
    return true;
}

// Handles are stable for the lifetime of the host. Closing a session does
// not allow queued UI responses to address a later session at the same index.
fn valid(app: const Agent&, id: i64) -> bool {
    return !app.closed && id >= 0 && id < app.sessions.len && !app.sessions[id].closed;
}

fn session(app: Agent&, mode: i64 = 0, context: packages::Context = packages::Context { .. }) -> i64 {
    return open_session(app, "", mode, context);
}

fn resume_session(app: Agent&, sid: const u8[:], mode: i64 = 0, context: packages::Context = packages::Context { .. }) -> i64 {
    if !store::valid_id(sid) { return -1; }
    return open_session(app, sid, mode, context);
}

fn package_binding(app: const Agent&, id: i64) -> u8[>..] {
    if !valid(app, id) { return str(""); }
    return str(app.sessions[id].package_context.binding[..]);
}

fn current_package_binding(app: const Agent&, id: i64) -> u8[>..] {
    return package_binding(app, id);
}

fn open_session(app: Agent&, existing: const u8[:], mode: i64, context: const packages::Context&) -> i64 {
    if app.closed || app.workspace.len == 0 || mode < 0 || mode > 3 || !packages::ready(context) { return -1; }
    for current in app.sessions {
        if !current.closed && current.session[..] == existing { return -1; }
    }
    let id = app.sessions.len;
    let root = config::join_path(app.workspace, ".aster");
    let sid = if existing.len == 0 { store::unique() } else { str(existing) };
    var dir: u8[>..] = [];
    var totals = agent::Usage { .. };
    let host = tools::HostFeatures { strict: contract::applies(app.suites, app.workspace), semantic: app.semantic, .. };
    if existing.len == 0 {
        if !store::create(root, app.workspace, sid, app.model_id, dir, "interactive") ||
           !standing::bootstrap(dir, sid, app.workspace, "", mode, host, 4) ||
           !snapshot::create(app.sessions_dir, app.workspace, sid, app.model_id, app.model.context, context.binding) { return -1; }
    } else {
        var prior: u8[>..] = [];
        var previous: u8[>..] = [];
        var journal = effects::Journal { .. };
        if !store::locate(root, app.workspace, sid, dir) ||
           !store::load(root, dir, app.workspace, sid, prior, previous, app.sessions_dir) ||
           !snapshot::verify_usage(app.sessions_dir, app.workspace, dir, sid, totals, channel::ByteChannel { id: 0 }, context.binding) ||
           effects::inspect(journal, dir, sid).len > 0 { return -1; }
    }
    if dir.len > 4096 { return -1; }
    if app.search.id == 0 {
        app.search = channel::open<agent::SearchJob>(16, 32768);
        if app.search.id == 0 { return -1; }
        var location: u8[..4096] = "";
        var trace: u8[..4096] = "";
        app.index_thread = thread_spawn(retrieval::worker, app.search, app.semantic, location, trace);
    }
    var state = Session { mode: mode, package_context: context, host: host, totals: totals, .. };
    app.registries.push(hostext::Registry { .. });
    for peer in app.connectors { hostext::install(app.registries, id, app.workspace, peer); }
    state.session.append(sid);
    state.directory.append(dir);
    app.sessions.push(state);
    return id;
}

fn history(app: const Agent&, id: i64, messages: u8[>..]&) -> bool {
    if !valid(app, id) || app.sessions[id].active { return false; }
    let state = app.sessions[id];
    let root = config::join_path(app.workspace, ".aster");
    var body: u8[>..] = [];
    var model: u8[>..] = [];
    if !store::load(root, state.directory, app.workspace, state.session, body, model, app.sessions_dir) ||
       !snapshot::verify(app.sessions_dir, app.workspace, state.directory, state.session, channel::ByteChannel { id: 0 }, state.package_context.binding) { return false; }
    format(messages, "[", body[..], "]");
    return true;
}

// Narrow the tool surface of this session. Names are exact, including
// casing. A rejected update leaves the previous policy intact.
fn restrict_tools(app: Agent&, id: i64, names: const u8[:]) -> bool {
    if !valid(app, id) || app.sessions[id].active || names.len > 8192 { return false; }
    let catalog = tool_definitions(app, id);
    var table: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let offered, issue = json::parse(catalog, table, bytes);
    guard offered else { return false; }
    if issue.len > 0 || !value::is_array(offered) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let entries, err = json::parse(names, nodes, decoded);
    guard entries else { return false; }
    if err.len > 0 || !value::is_array(entries) { return false; }
    var next = tools::HostFeatures { tool_scope: "\n", .. };
    json::each(entries) { entry =>
        let name, text = json::as_string(entry);
        if !text || name.len == 0 || contains(name, '\n') || contains(name, 0) ||
            next.tool_scope.len + name.len + 1 > 2048 || tools::permitted(next, name) { return false; }
        var found = false;
        json::each(offered) { item =>
            if value::text(json::member(item, "function"), "name") == name { found = true; }
        }
        if !found { return false; }
        next.tool_scope.append(name);
        next.tool_scope.push('\n');
    }
    app.sessions[id].host.tool_scope = next.tool_scope;
    return true;
}

fn tool_definitions(app: const Agent&, id: i64) -> u8[>..] {
    if !valid(app, id) { return str(""); }
    let state = app.sessions[id];
    let registry = hostext::at(app.registries, id);
    return str("[", tools::schemas(false, false, state.mode, hostext::surfaces(registry), state.host)[..], "]");
}

fn close_session(app: Agent&, id: i64) -> bool {
    if !valid(app, id) || app.sessions[id].active || app.sessions[id].family.children.len != 0 { return false; }
    for ticket in app.extraction { if ticket.thread >= 0 && ticket.owner == id { return false; } }
    let s: Session& = app.sessions[id];
    s.grants = 0;
    s.budget = governance::Handler { .. };
    governance::remove(app.hooks, id, "");
    workers::remove(app.workers, id);
    lanes::clear(app.external, id);
    hostext::replace(app.registries, id, hostext::Registry { .. });
    runview::retire(app.views, app.blocks, id, 0);
    runview::clear_pending(app.confirmations, id);
    runctl::evict(app.receipts, id, true);
    breaker::dispose(s.circuit);
    s.circuit = breaker::Scope { .. };
    s.closed = true;
    return true;
}

fn release_turn(s: Session&) {
    if s.replies.id != 0 {
        channel::close(s.replies);
        channel::release(s.replies);
        s.replies = channel::ByteChannel { id: 0 };
    }
    if s.controls.id != 0 {
        channel::close(s.controls);
        channel::release(s.controls);
        s.controls = channel::ByteChannel { id: 0 };
    }
    if sync::cancel_token_valid(s.cancel) { sync::cancel_token_release(s.cancel); }
    if sync::cancel_token_valid(s.admission) { sync::cancel_token_release(s.admission); }
    s.admitted = false;
    s.pending.clear();
    s.generating = false;
    s.active = false;
    s.thread = -1;
}

fn send(app: Agent&, id: i64, text: const u8[:], schema_json: const u8[:] = "") -> bool {
    if text.len > 8388608 { return false; }
    let request = str("[{\"type\":\"text\",\"text\":", value::quoted(text)[..], "}]");
    return send_with_attachments(app, id, request, schema_json);
}

fn send_with_attachments(app: Agent&, id: i64, parts: const u8[:], schema_json: const u8[:] = "") -> bool {
    if !valid(app, id) || app.sessions[id].active || parts.len > 33554432 || schema_json.len > 1048576 ||
       (schema_json.len > 0 && !schema::supported(schema_json)) { return false; }
    var text: u8[>..] = [];
    var user: u8[>..] = [];
    var table: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let list, err = json::parse(parts, table, bytes);
    if err.len > 0 || !agent::convert_prompt(list, text, user, false, schema_json) { return false; }
    return spawn_turn(app, id, text, user, schema_json, "", false);
}

// The host chooses a protocol run ID. This value is data in the journal,
// never a path component. The prompt ID remains local to the worker.
fn spawn_run_with_id(app: Agent&, id: i64, run_id: const u8[:], text: const u8[:], image: const u8[:] = "") -> bool {
    if text.len > 65536 || trim(text).len == 0 || contains(text, 0) || !valid_run_id(run_id) { return false; }
    let request = str("[{\"type\":\"text\",\"text\":", value::quoted(text)[..], "}]");
    var rendered: u8[>..] = [];
    var user: u8[>..] = [];
    var table: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let parts, err = json::parse(request, table, bytes);
    if err.len > 0 || !agent::convert_prompt(parts, rendered, user, false, "") { return false; }
    return spawn_turn(app, id, rendered, user, "", run_id, false, image);
}

fn valid_run_id(name: const u8[:]) -> bool {
    return name.len <= 256 && trim(name).len > 0 && !contains(name, '\r') && !contains(name, '\n') && !contains(name, 0);
}

fn spawn_turn(app: Agent&, id: i64, text: const u8[:], user: const u8[:], schema_json: const u8[:],
              requested: const u8[:], recover: bool, image: const u8[:] = "", checkpoint: const u8[:] = "") -> bool {
    if image.len > 0 && (!packages::valid_sha256(image) || requested.len == 0 ||
       (recover && !valid_run_id(checkpoint))) { return false; }
    if requested.len > 0 && (!valid_run_id(requested) || runview::find_run(app.views, id, requested) >= 0) { return false; }
    if !begin_invocation(app, id) { return false; }
    let prompt = app.sessions[id].prompt;
    let epoch = app.sessions[id].epoch;
    let sid = app.sessions[id].session;
    runctl::evict(app.receipts, id, true);
    runctl::begin(app.sessions[id].control, sid, prompt, epoch, requested);
    runview::begin(app.views, app.blocks, id, epoch, sid, app.sessions[id].control.run_id, text, app.sessions[id].limits,
        time_ns() / 1000000, app.sessions[id].package_context.binding);
    var run = make_run(app, id, text);
    run.host_run = app.sessions[id].control.run_id;
    if image.len > 0 {
        run.protocol_image.append(image);
        run.protocol_base.append(gitops::capture_tree(app.workspace));
        run.protocol_checkpoint.append(checkpoint);
        app.views[app.views.len-1].release_id = run.protocol_image;
        app.views[app.views.len-1].checkpoint = run.protocol_checkpoint;
    }
    let input = if recover { str("") } else { str(text) };
    let submission = agent::Submission { prompt_id: prompt[..], text: input[..], user: user,
        resume: recover, output_schema: schema_json, .. };
    app.sessions[id].thread = thread_spawn(agent::worker, copy(run), copy(submission));
    return true;
}

fn begin_invocation(app: Agent&, id: i64) -> bool {
    if !valid(app, id) || app.sessions[id].active { return false; }
    if !policy::can_queue(app.waiting.len) { app.scheduler.rejected++; return false; }
    let s: Session& = app.sessions[id];
    s.cancel = sync::cancel_token_new();
    if s.circuit.id == 0 { s.circuit = breaker::create(app.headless.max_failures, app.headless.suspend_ms); }
    s.admission = sync::cancel_token_new();
    s.replies = channel::open_bytes(4, 67108864);
    s.controls = channel::open_bytes(64, 135169);
    if s.replies.id == 0 || s.controls.id == 0 || !sync::cancel_token_valid(s.admission) || !sync::cancel_token_valid(s.cancel) {
        release_turn(s);
        return false;
    }
    s.epoch++;
    s.control = runctl::Snapshot { .. };
    s.prompt.clear();
    s.prompt.append(store::unique());
    s.active = true;
    app.active++;
    let ticket = workqueue::Ticket { owner: id, priority: s.priority, queued: clock_ns(), cancel: s.cancel };
    workqueue::enqueue(app.waiting, app.scheduler, ticket);
    admit(app);
    return true;
}

fn admit(app: Agent&) {
    while app.scheduler.active < app.scheduler.max_active && app.waiting.len > 0 {
        let now = clock_ns();
        let i = workqueue::select(app.waiting, now, false);
        if i < 0 { break; }
        let job = workqueue::take(app.waiting, app.scheduler, i, now, false);
        app.sessions[job.owner].admitted = true;
        sync::cancel_token_mark_done(app.sessions[job.owner].admission);
    }
}

fn make_run(app: const Agent&, id: i64, text: const u8[:]) -> agent::Run {
    let s = app.sessions[id];
    let root = config::join_path(app.workspace, ".aster");
    let registry = hostext::at(app.registries, id);
    var run = agent::Run {
        owner: id, observe: true, publish_plan: s.mode == 1,
        session: s.session, workspace: app.workspace, client_workspace: app.workspace,
        root: "", directory: s.directory, model: app.model, provider: app.provider, role: "", mode: s.mode,
        cancel: s.cancel, replies: s.replies, controls: s.controls,
        prior_tokens: s.totals.input + s.totals.output, sessions_dir: app.sessions_dir,
        started_ms: time_ns() / 1000000, max_tool_rounds: app.max_tool_rounds, observation_entries: app.observation_entries,
        engineering: 4, session_grants: s.grants, search: app.search, host: s.host,
        remote: hostext::surfaces(registry)[..], runtime_tasks: registry.tasks[..], suites: app.suites[..], connectors: registry.peers[..],
        skill_dirs: app.skills[..], local_skills: app.local_skills[..], inline_skills: registry.documents[..],
        memory_dir: app.memory_dir[..], memory: app.memory, headless: app.headless, circuit: s.circuit, package_context: s.package_context,
        governance: governance::select(app.hooks, id, s.budget), profiles: workers::select(app.workers, id)[..],
        lanes: s.lanes, pool: app.pool, admission: s.admission, .. };
    run.root.append(root);
    run.reply_language.append(agent::language(text));
    return run;
}

fn cancel(app: Agent&, id: i64, epoch: i64 = 0) -> bool {
    if !valid(app, id) { return false; }
    let s: Session& = app.sessions[id];
    if !s.active || (epoch != 0 && epoch != s.epoch) { return false; }
    s.control.active = false;
    sync::cancel_token_cancel(s.cancel);
    taskhost::cancel_turn(s.family, s.epoch);
    return true;
}

fn run_control_snapshot(app: const Agent&, id: i64) -> runctl::Snapshot, bool {
    if !valid(app, id) || !app.sessions[id].active || app.sessions[id].control.run_id.len == 0 {
        return runctl::Snapshot { .. }, false;
    }
    return app.sessions[id].control, true;
}

fn control_receipt(app: const Agent&, id: i64, epoch: i64, key: const u8[:]) -> runctl::Receipt, bool {
    if !valid(app, id) { return runctl::Receipt { .. }, false; }
    let index = runctl::lookup(app.receipts, id, epoch, key);
    if index < 0 { return runctl::Receipt { .. }, false; }
    return app.receipts[index], true;
}

fn submit_control(app: Agent&, id: i64, epoch: i64, key: const u8[:], input: const u8[:],
                  stop: bool, expected_run: const u8[:], revision: i64, deadline_ms: i64) -> bool {
    if !valid(app, id) || epoch <= 0 { return false; }
    let s: Session& = app.sessions[id];
    if s.epoch != epoch || s.control.run_id.len == 0 { return false; }
    let accepted, fire = runctl::submit(app.receipts, s.control, s.controls, id, epoch, key, input, stop,
        expected_run, revision, deadline_ms, time_ns() / 1000000);
    if fire {
        sync::cancel_token_cancel(s.cancel);
        taskhost::cancel_turn(s.family, epoch);
    }
    return accepted;
}

fn steer(app: Agent&, id: i64, epoch: i64, key: const u8[:], correction: const u8[:],
         expected_run: const u8[:] = "", revision: i64 = -1, deadline_ms: i64 = 0) -> bool {
    return submit_control(app, id, epoch, key, correction, false, expected_run, revision, deadline_ms);
}

fn interrupt(app: Agent&, id: i64, epoch: i64, key: const u8[:], reason: const u8[:] = "",
             expected_run: const u8[:] = "", revision: i64 = -1, deadline_ms: i64 = 0) -> bool {
    return submit_control(app, id, epoch, key, reason, true, expected_run, revision, deadline_ms);
}

fn respond(app: Agent&, id: i64, key: const u8[:], result: const u8[:]) -> bool {
    if !valid(app, id) || key.len == 0 || result.len > 33554432 { return false; }
    let s: Session& = app.sessions[id];
    if !s.active || s.pending[..] != key || sync::cancel_token_is_canceled(s.cancel) { return false; }
    var table: json::Node[>..] = [];
    var input: u8[>..] = [];
    let payload, problem = json::parse(result, table, input);
    if problem.len > 0 || !value::is_object(payload) { return false; }
    let reply = str("{\"jsonrpc\":\"2.0\",\"id\":", value::quoted(key)[..], ",\"result\":", result, "}");
    if channel::try_send(s.replies, reply) != 1 { return false; }
    s.pending.clear();
    runview::clear_pending(app.confirmations, id);
    return true;
}

fn confirm_tool_use(app: Agent&, id: i64, key: const u8[:], allowed: bool) -> bool {
    let option = if allowed { "allow-once" } else { "reject-once" };
    return respond(app, id, key, str("{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"", option, "\"}}"));
}

fn complete_external_task(app: Agent&, id: i64, key: const u8[:], success: bool,
                          output: const u8[:], exit_code: i64 = 0) -> bool {
    if !valid(app, id) || key.len == 0 || exit_code < 0 || exit_code > 2147483647 || output.len > 8388608 { return false; }
    let s = app.sessions[id];
    var delivered = false;
    for task in app.external {
        if task.owner != id || !policy::accept_external(s.active, sync::cancel_token_is_canceled(s.cancel),
            s.epoch == task.epoch, task.key == key, clock_ns(), task.deadline) { continue; }
        let response = str("{\"task_id\":", value::quoted(key)[..], ",\"success\":", success, ",\"exit_code\":", exit_code,
            if success { ",\"output\":" } else { ",\"error\":" }, value::quoted(output)[..], "}");
        delivered = channel::try_send(task.reply, response) == 1;
        break;
    }
    if delivered { lanes::clear(app.external, id); }
    return delivered;
}

fn decline_external(app: Agent&, event: const Update&) {
    if event.kind == agent::EXTERNAL_TASK {
        complete_external_task(app, event.owner, event.key, false, "This synchronous host has no external task listener");
    }
}

// Return data only. Mailboxes and native cancellation handles belong to
// the host, even when its caller stops reading a stream after one event.
struct Update {
    kind: i64 = -1,
    owner: i64 = -1,
    epoch: i64 = 0,
    key: u8[] = "",
    data: u8[] = "",
    usage: agent::Usage = agent::Usage { .. },
    metadata: u8[] = "",
    retention_error: i64 = 0,
}

fn subagent_tasks(app: const Agent&, id: i64, pending: bool = false) -> u8[>..] {
    if !valid(app, id) { return str(""); }
    let order = taskview::chronological(app.tasks, app.sessions[id].session);
    var body = str("[");
    for index in order {
        let row: const taskview::State& = app.tasks[index];
        if pending && row.finished > 0 { continue; }
        if body.len > 1 { body.push(','); }
        body.append(taskview::snapshot(row)[..]);
    }
    body.push(']');
    return body;
}

fn pending_subagent_tasks(app: const Agent&, id: i64) -> u8[>..] {
    return subagent_tasks(app, id, true);
}

fn subagent_task(app: const Agent&, id: i64, key: const u8[:]) -> u8[>..] {
    if !valid(app, id) { return str(""); }
    let at = taskview::index(app.tasks, app.sessions[id].session, key);
    if at < 0 { return str(""); }
    return taskview::snapshot(app.tasks[at]);
}

fn cancel_subagent_task(app: Agent&, id: i64, key: const u8[:]) -> bool {
    if !valid(app, id) || key.len == 0 { return false; }
    let s: Session& = app.sessions[id];
    return taskhost::cancel_task(s.family, s.active, key);
}

fn settle_usage(app: Agent&, id: i64) {
    let s: Session& = app.sessions[id];
    if s.active || s.background.calls == 0 { return; }
    if !snapshot::background(app.sessions_dir, app.workspace, s.directory, s.session, s.background) {
        s.totals.incomplete = true;
    }
    s.background = agent::Usage { .. };
}

fn child_start(app: Agent&, event: const agent::Event&, spawn: u8[>..]&) -> bool {
    let s: Session& = app.sessions[event.owner];
    if !s.active { agent::settle(event.mailbox, false, "Task cancelled before launch."); return false; }
    var run = agent::Run { owner: event.owner, session: s.session, workspace: app.workspace, client_workspace: app.workspace,
        root: "", directory: s.directory, model: app.model, provider: app.provider, role: "", mode: s.mode,
        cancel: s.cancel, replies: channel::ByteChannel { id: 0 }, observation_entries: app.observation_entries, search: app.search, host: s.host,
        governance: governance::select(app.hooks, event.owner, s.budget),
        profiles: workers::select(app.workers, event.owner)[..], pool: app.pool, .. };
    run.root.append(config::join_path(app.workspace, ".aster"));
    if !taskhost::start(s.family, s.epoch, run, event, spawn) { return false; }
    taskview::observe(app.tasks, s.session, spawn);
    app.active++;
    return true;
}

fn retain(app: Agent&, event: const agent::Event&) {
    if !app.memory.extract || event.retention_prompt.len == 0 || event.retention_answer.len == 0 { return; }
    let s = app.sessions[event.owner];
    if sync::cancel_token_is_canceled(s.cancel) { return; }
    var run = agent::Run { owner: -1, session: s.session, workspace: app.workspace,
        client_workspace: app.workspace, root: "", directory: s.directory,
        model: app.model, provider: app.provider, role: "", mode: 1, cancel: sync::cancel_token_none(),
        replies: channel::ByteChannel { id: 0 }, memory_dir: app.memory_dir[..], memory: app.memory, headless: app.headless,
        governance: governance::select(app.hooks, event.owner, s.budget), pool: app.pool, .. };
    run.root.append(config::join_path(app.workspace, ".aster"));
    if retention_host::start(app.extraction, app.serial, app.tasks, run, s.epoch, event) { app.active++; }
}

// One event pump owns this process's typed agent queue. Every running
// session has its own cancellation token, permission mailbox and epoch.
fn stream(app: Agent&, timeout_ms: i64 = 1000) -> Update, bool {
    if !app.closed && app.deferred_position < app.deferred_updates.len {
        for update, i in app.deferred_updates {
            if i == app.deferred_position {
                app.deferred_position++;
                return copy(update), true;
            }
        }
    }
    app.deferred_updates.clear();
    app.deferred_position = 0;
    return pump(app, timeout_ms);
}

fn pump(app: Agent&, timeout_ms: i64) -> Update, bool {
    let event, ok = receive(app, timeout_ms);
    if !ok { return Update { .. }, false; }
    let id = event.owner;
    let now = time_ns() / 1000000;
    if event.kind == agent::EXECUTION_STARTED {
        runview::started(app.active_calls, id, event.epoch, event.key, event.data, now);
    } else if event.kind == agent::UPDATE {
        runview::observe_completion(app.active_calls, id, event.epoch, event.data);
    } else if event.kind == agent::REQUEST && app.sessions[id].pending[..] == event.key {
        runview::requested(app.confirmations, id, event.epoch, event.key, event.data, now);
    } else if event.kind == agent::FINISHED || event.kind == agent::ERROR || event.kind == agent::HOST_TOOL_RESULT {
        runview::finish_calls(app.active_calls, id, event.epoch);
        runview::clear_pending(app.confirmations, id);
    }
    if event.kind != agent::EXTRACT_RESULT {
        for i in app.views.len {
            if app.views[i].owner != id || app.views[i].epoch != event.epoch { continue; }
            runview::record(app.views[i], app.blocks, event.kind, event.key, event.data, event.metadata, event.usage, now);
            break;
        }
    }
    return event, true;
}

fn receive(app: Agent&, timeout_ms: i64) -> Update, bool {
    if app.closed || app.active == 0 || timeout_ms < 0 { return Update { .. }, false; }
    let event, available = qget<agent::Event>(timeout_ms);
    if !available { return Update { .. }, false; }
    if event.kind == agent::EXTRACT_RESULT {
        let ticket = app.extraction[event.owner];
        retention_host::finish(app.extraction, app.tasks, event);
        app.active--;
        let dst: Session& = app.sessions[ticket.owner];
        workqueue::record(dst.middleware, event.usage, false);
        agent::accumulate(dst.totals, event.usage);
        agent::accumulate(dst.background, event.usage);
        settle_usage(app, ticket.owner);
        return Update { kind: event.kind, owner: ticket.owner, epoch: ticket.epoch, key: copy(event.key),
            data: copy(event.data), usage: event.usage, retention_error: event.retention_error, .. }, true;
    }
    if !valid(app, event.owner) { return Update { .. }, false; }
    let id = event.owner;
    var epoch = app.sessions[id].epoch;
    if event.kind == agent::TASK_START {
        var spawn: u8[>..] = [];
        let started = child_start(app, event, spawn);
        return Update { kind: if started { agent::CHILD_START } else { agent::TASK_START }, owner: id, epoch: epoch,
            key: copy(event.key), data: spawn[..], .. }, true;
    }
    let s: Session& = app.sessions[id];
    if event.kind == agent::MODEL_OPENED {
        s.generating = true;
        runctl::open_turn(s.control);
    } else if event.kind == agent::MODEL_CLOSED {
        s.generating = false;
    } else if event.kind == agent::HOST_EXCHANGE {
        workqueue::record(s.middleware, event.usage, event.key == "stream");
    } else if event.kind == agent::EXTERNAL_TASK {
        if !s.active || sync::cancel_token_is_canceled(s.cancel) || clock_ns() >= event.deadline_ns { return Update { .. }, false; }
        app.external.push(lanes::Pending { owner: id, epoch: epoch, key: copy(event.key), data: copy(event.data),
            deadline: event.deadline_ns, reply: event.mailbox });
    } else if event.kind == agent::EXTERNAL_DONE {
        lanes::clear(app.external, id);
    } else if event.kind == agent::STEER_RESULT {
        runctl::acknowledge(app.receipts, s.control, id, event.key, event.data.len == 0);
    } else if event.kind == agent::TASK_CONTROL {
        taskhost::control(s.family, app.tasks, s.session, s.active, event);
    } else if event.kind == agent::JOB_START {
        taskhost::start_shell(s.family, app.tasks, s.session, event);
    } else if event.kind == agent::REQUEST {
        s.pending.clear();
        if !sync::cancel_token_is_canceled(s.cancel) { s.pending.append(event.key); }
    } else if event.kind == agent::FINISHED || event.kind == agent::ERROR || event.kind == agent::HOST_TOOL_RESULT {
        thread_wait(s.thread);
        if s.admitted { workqueue::release(app.scheduler, s.priority, sync::cancel_token_is_canceled(s.cancel)); }
        else {
            for i in app.waiting.len {
                if app.waiting[i].owner == id {
                    workqueue::take(app.waiting, app.scheduler, i, clock_ns(), true);
                    break;
                }
            }
        }
        runctl::finish(app.receipts, s.control, id, event.key == "cancelled");
        if event.kind == agent::FINISHED { retain(app, event); }
        s.last = event.usage;
        agent::accumulate(s.totals, event.usage);
        s.grants = s.grants | event.usage.grants;
        lanes::clear(app.external, id);
        release_turn(s);
        app.active--;
        settle_usage(app, id);
        admit(app);
    } else {
        if event.kind == agent::JOB_END || event.kind == agent::CHILD_START || event.kind == agent::CHILD_END ||
           event.kind == agent::NOTICE || event.kind == agent::CHILD_PROGRESS || event.kind == agent::TASK_FINISHED {
            taskview::observe(app.tasks, s.session, event.data);
        }
        taskhost::observe(s.family, s.cancel, event);
        if event.kind == agent::JOB_END { taskhost::finish_shell(s.family, event.key); }
        if event.kind == agent::CHILD_PROGRESS || event.kind == agent::CHILD_TOOL || event.kind == agent::TASK_FINISHED {
            var index = -1;
            for item, i in s.family.children {
                if item.uid[..] == event.key { index = i; epoch = item.epoch; break; }
            }
            if event.kind == agent::TASK_FINISHED && index >= 0 {
                if taskhost::finish(s.family, index, event) {
                    agent::accumulate(s.totals, event.usage);
                    agent::accumulate(s.background, event.usage);
                    settle_usage(app, id);
                }
                app.active--;
            }
        }
    }
    // ACP writes a suffix for its own _meta envelope. Embedded consumers
    // receive a standalone object, as they do for direct tool results.
    let meta = if event.kind == agent::FINISHED && starts_with(event.metadata, ",") {
        str("{", event.metadata[1..], "}")
    } else { str(event.metadata) };
    return Update { kind: event.kind, owner: id, epoch: epoch, key: copy(event.key), data: copy(event.data),
        usage: event.usage, metadata: meta[..] }, true;
}

// Complete only the post-turn extraction backlog. Never drain a different
// interactive turn or an outstanding child behind its caller's back.
fn settle_memory(app: Agent&) -> bool {
    var count = 0;
    for ticket in app.extraction { if ticket.thread >= 0 { count++; } }
    if app.active != count { return false; }
    while app.active > 0 { let _, _ = stream(app); }
    return true;
}

fn structured_output_from_response(document: const u8[:], response: const u8[:], out: u8[>..]&) -> bool {
    return schema::extract(document, response, out);
}

fn structured_output(event: const Update&, out: u8[>..]&) -> bool {
    if event.kind != agent::FINISHED || event.key != "end_turn" || event.metadata.len == 0 { return false; }
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let meta, issue = json::parse(event.metadata, nodes, bytes);
    let result = json::member(meta, "structuredOutput");
    if issue.len != 0 || !result || json::member(meta, "structuredOutputError") { return false; }
    out.append(value::encode(result));
    return true;
}

// Hosts that want interactive approvals or concurrent turns drive stream()
// themselves. The synchronous convenience method declines all requests.
fn run(app: Agent&, id: i64, prompt: const u8[:], answer: u8[>..]&, schema_json: const u8[:] = "") -> bool {
    if !valid(app, id) || !settle_memory(app) || !send(app, id, prompt, schema_json) { return false; }
    while app.sessions[id].active {
        let event, received = stream(app);
        if !received { continue; }
        decline_external(app, event);
        if event.kind == agent::REQUEST { confirm_tool_use(app, id, event.key, false); }
        if event.kind == agent::TEXT { answer.append(event.data); }
        if event.kind == agent::FINISHED {
            if schema_json.len == 0 { return event.key == "end_turn"; }
            var parsed: u8[>..] = [];
            return structured_output(event, parsed);
        }
    }
    return false;
}

fn close(app: Agent&) {
    if app.closed { return; }
    for i in app.sessions.len {
        cancel(app, i);
        for child in app.sessions[i].family.children { retention::cancel(child.gate, child.stop); }
    }
    for ticket in app.extraction {
        if ticket.thread >= 0 { retention::cancel(ticket.gate, ticket.cancel); }
    }
    while app.active > 0 { let _, _ = stream(app); }
    for i in app.sessions.len { close_session(app, i); }
    if app.search.id != 0 {
        channel::close(app.search);
        thread_wait(app.index_thread);
        channel::release(app.search);
        app.search.id = 0;
        app.index_thread = -1;
    }
    app.model = config::Model { .. };
    app.provider = config::Provider { .. };
    app.receipts.clear();
    app.deferred_updates.clear();
    modelpool::close(app.pool);
    app.scheduler.closed = true;
    app.closed = true;
}

// Completed turns have already committed a WAL snapshot. Flush the same
// generation under its lease rather than creating a second transcript.
fn save(app: Agent&, id: i64) -> bool {
    if !valid(app, id) || app.sessions[id].active { return false; }
    var pending_memory = false;
    for ticket in app.extraction { if ticket.thread >= 0 && ticket.owner == id { pending_memory = true; } }
    if pending_memory && !settle_memory(app) { return false; }
    let s = app.sessions[id];
    var log = effects::Journal { .. };
    if effects::open(log, s.directory, s.session).len > 0 { return false; }
    defer effects::close(log);
    let path = store::snapshot_path(store::snapshot_root(app.sessions_dir), s.session);
    return snapshot::verify(app.sessions_dir, app.workspace, s.directory, s.session, channel::ByteChannel { id: 0 }, s.package_context.binding) &&
        runview::save_windows(store::snapshot_root(app.sessions_dir), s.session, id, app.views, app.blocks) &&
        sync_file(log.file) && sync_file(path);
}
