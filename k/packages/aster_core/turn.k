namespace agent;
import std;
import aster_web.circuit;
import os;
import channel;
import sync;
import json;
import base64;
import .value;
import .store;
import .config;
import .catalog;
import .plugins;
import .governance;
import .worker_profiles;
import .lanes;
import .model_pool;
import aster_packages;

// Only the dispatcher owns the wire and session registry. Workers send complete
// events on the typed FIFO, including their final event before thread_wait().
const INPUT = 0;
const CLOSED = 1;
const OVERSIZE = 2;
const TEXT = 3;
const THOUGHT = 4;
const UPDATE = 5;
const REQUEST = 6;
const CHILD_START = 7;
const CHILD_END = 8;
const FINISHED = 9;
const ERROR = 10;
const NOTICE = 11;
const SEARCH_RESULT = 12;
const JOB_START = 13;
const JOB_END = 14;
const CATALOG_RESULT = 15;
const STATUS_RESULT = 16;
const HISTORY_RESULT = 17;
const MODEL_RESULT = 18;
const GOAL_ACTIVITY = 19;
const MCP_RESULT = 20;
const FINAL_ANSWER = 21;
const SUGGESTION_RESULT = 22;
const STEER_RESULT = 23;
const HOST_RESULT = 24;
const WORKTREE_RESULT = 25;
const TITLE_RESULT = 26;
const EXTRACT_RESULT = 28;
const TASK_START = 29;
const TASK_CONTROL = 30;
const TASK_FINISHED = 31;
const CHILD_PROGRESS = 32;
const CHILD_TOOL = 33;
const TURN_COUNT = 34;
const RUN_OPENED = 35;
const MODEL_OPENED = 36;
const MODEL_CLOSED = 37;
const MESSAGE_COUNT = 38;
const HOST_TOOL_RESULT = 39;
const EXECUTION_STARTED = 40;
const HOST_GUARD_NOTICE = 41;
const HOST_HOOK_EVENT = 42;
const EXTERNAL_TASK = 43;
const EXTERNAL_DONE = 44;
const HYBRID_TASK = 45;
const HOST_EXCHANGE = 46;
const PACKAGE_BOUND = 47;
const SCOPE_TREE_UPDATED = 48;
const APPROVAL_EXPIRED = 51;
const APPROVAL_ANSWERED = 52;
const BTW_RESULT = 49;

struct SearchJob {
    queued: i64 = 0,
    workspace: u8[..4096] = "",
    key: u8[..4096] = "",
    session: u8[..128] = "",
    query: u8[..2048] = "",
    operation: u8[..1024] = "",
    lexical: bool = false,
    vector_only: bool = false,
    scope: u8[..4096] = "",
    limit: i64 = 8,
    replies: channel::ByteChannel = channel::ByteChannel { id: 0 },
}


// Only TASK_START carries this snapshot. It is separate from model-supplied JSON.
struct TaskPrefix {
    messages: u8[] = "",
    digest: u8[] = "",
    scope: u8[] = "",
}

struct Event {
    kind: i64,
    approval: bool = false,
    owner: i64 = -1,
    token: sync::CancelToken = sync::CancelToken { .. },
    key: u8[] = "",
    data: u8[] = "",
    usage: Usage = Usage { .. },
    directory: u8[] = "",
    turns: i64 = 0,
    messages: i64 = 0,
    metadata: u8[] = "",
    task_prefix: TaskPrefix = TaskPrefix { .. },
    retention_error: i64 = 0,
    retention_related: u8[] = "",
    retention_prompt: u8[] = "",
    retention_answer: u8[] = "",
    mailbox: channel::ByteChannel = channel::ByteChannel { id: 0 },
    deadline_ns: i64 = 0,
}

fn post(event: Event) {
    while !qput(event) { sleep_ms(1); }
}

struct InlineSkill {
    name: u8[],
    document: u8[],
}

fn turn_limit(value: const u8[:]) -> i64 {
    if value.len == 0 { return 0; }
    for c in value { if !ascii::is_digit(c) { return 0; } }
    let count, ok = parse_uint(value);
    if !ok || count == 0 || count > 4294967295 { return 0; }
    return count as! i64;
}

struct Run {
    owner: i64,
    observe: bool = false,
    publish_plan: bool = false,
    session: u8[..128],
    workspace: u8[..4096],
    client_workspace: u8[..4096],
    additional_directories: u8[] = "",
    root: u8[..4096],
    directory: u8[..4096],
    model: config::Model,
    provider: config::Provider,
    role: u8[..4096],
    mode: i64,
    cancel: sync::CancelToken,
    replies: channel::ByteChannel,
    outputs: channel::ByteChannel = channel::ByteChannel { id: 0 },
    output_lock: sync::Mutex = sync::Mutex { .. },
    controls: channel::ByteChannel = channel::ByteChannel { id: 0 },
    confirmation_sec: i64 = 1800,
    track_approvals: bool = false,
    client_read: bool = false,
    client_write: bool = false,
    prior_tokens: i64 = 0,
    sessions_dir: u8[..4096] = "",
    started_ms: i64 = 0,
    unattended: bool = false,
    terminal: bool = false,
    english_ui: bool = false,
    reply_language: u8[..32] = "",
    max_tool_rounds: i64 = 0,
    observation_entries: i64 = config::DEFAULT_OBSERVATION_ENTRIES,
    max_turns: i64 = 0,
    continuation: bool = false,
    deferred_goal: bool = false,
    unreconciled: bool = false,
    engineering: i64 = 0,
    session_grants: i64 = 0,
    effort: u8[..16] = "",
    search: channel::Channel<SearchJob> = channel::Channel<SearchJob> { id: 0 },
    host: tools::HostFeatures = tools::HostFeatures { .. },
    wiki_root: u8[..4096] = "",
    plugins: plugin::Scope = plugin::Scope { .. },
    surfaces: plugin::Surface[] = [],
    remote: u8[] = "",
    runtime_tasks: packages::Projection[] = [],
    suites: contract::Suite[] = [],
    connectors: connector::Declaration[] = [],
    instructions: u8[..32768] = "",
    skill_dirs: u8[] = "",
    local_skills: u8[] = "",
    inline_skills: InlineSkill[] = [],
    skills: u8[..16384] = "",
    memory_dir: u8[] = "",
    circuit: breaker::Scope = breaker::Scope { .. },
    headless: config::Headless = config::Headless { .. },
    memory: config::MemoryOptions = config::MemoryOptions { extract: false, .. },
    recalled: u8[..16384] = "",
    package_context: packages::Context = packages::Context { .. },
    knowledge: u8[..12288] = "",
    denies: u8[..4096] = "",
    allows: u8[..4096] = "",
    direct: bool = false,
    governance: governance::Rules = governance::Rules { .. },
    profiles: workers::Spec[] = [],
    lanes: lanes::Settings = lanes::Settings { .. },
    pool: modelpool::Pool = modelpool::Pool { .. },
    admission: sync::CancelToken = sync::CancelToken { .. },
    host_approval: u8[..128] = "",
    host_run: u8[..256] = "",
    protocol_image: u8[..71] = "",
    protocol_base: u8[..64] = "",
    protocol_checkpoint: u8[..256] = "",
    mcp_summary: u8[..8192] = "",
    session_rules: u8[..16384] = "",
}

struct Submission {
    prompt_id: u8[],
    text: u8[],
    user: u8[],
    compact: i64 = 0,
    snapshot: i64 = 0,
    resume: bool = false,
    output_schema: u8[] = "",
    title_done: sync::CancelToken = sync::CancelToken { .. },
}

struct Usage {
    grants: i64 = 0,
    last_status: i64 = 0,
    provider_rejected: bool = false,
    context_exceeded: bool = false,
    tools: i64 = 0,
    successes: i64 = 0,
    evidence: i64 = 0,
    errors: i64 = 0,
    continuations: i64 = 0,
    binds: i64 = 0,
    questions: i64 = 0,
    calls: i64 = 0,
    input: i64 = 0,
    output: i64 = 0,
    cached: i64 = 0,
    cache_written: i64 = 0,
    cache_reports: i64 = 0,
    write_reports: i64 = 0,
    incomplete: bool = false,
    verdict: i64 = 0,
    checks: i64 = 0,
    new_session_rules: u8[..4096] = "",
}

// Copy only the accounting fields. A child's checks, grants and terminal
// verdict never grant authority or verification to its parent.
fn accumulate(totals: Usage&, part: const Usage&) {
    totals.calls += part.calls;
    totals.input += part.input;
    totals.output += part.output;
    totals.cached += part.cached;
    totals.cache_written += part.cache_written;
    totals.cache_reports += part.cache_reports;
    totals.write_reports += part.write_reports;
    totals.incomplete = totals.incomplete || part.incomplete;
}

// Called only after ordinary authorization. External execution replaces
// the tool, while a hybrid subscription lets the local invocation continue.
fn routed_tool(run: const Run&, tool: const u8[:], args: const u8[:], result: u8[>..]&, status: i64&) -> bool, bool {
    if packages::task_name(tool) { return false, false; }
    let lane = lanes::for_tool(tool);
    let handler = run.lanes.lanes[lane];
    if handler.mode == lanes::INTERNAL { return false, false; }
    let key = store::unique();
    let deadline = clock_ns() + handler.timeout_ms * 1000000;
    let body = str("{\"task_id\":", value::quoted(key)[..], ",\"session_id\":", value::quoted(run.session)[..],
        ",\"lane\":\"", lanes::label(lane), "\",\"command_type\":", value::quoted(tool)[..],
        ",\"payload\":", args, ",\"timeout_ms\":", handler.timeout_ms, "}");
    if handler.mode == lanes::HYBRID {
        post(Event { kind: HYBRID_TASK, owner: run.owner, key: key[..], data: body[..], .. });
        return false, false;
    }
    let mailbox = channel::open_bytes(1, 8388608);
    if mailbox.id == 0 { result.append("Cannot create an external task"); return true, false; }
    defer channel::release(mailbox);
    post(Event { kind: EXTERNAL_TASK, owner: run.owner, key: key[..], data: body[..], mailbox: mailbox,
        deadline_ns: deadline, .. });
    defer post(Event { kind: EXTERNAL_DONE, owner: run.owner, key: key[..], .. });
    var response: u8[>..] = [];
    while clock_ns() < deadline && !sync::cancel_token_is_canceled(run.cancel) {
        let ready = channel::try_recv(mailbox, response);
        if ready < 0 { break; }
        if ready == 0 { sleep_ms(2); continue; }
        var nodes: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let answer, issue = json::parse(response, nodes, buf);
        if issue.len != 0 || value::text(answer, "task_id") != key[..] { break; }
        if !value::flag(answer, "success") { result.append(value::text(answer, "error")); return true, false; }
        status = value::number(answer, "exit_code", -1);
        result.append(value::text(answer, "output"));
        return true, status == 0;
    }
    result.append("External task unavailable, cancelled or timed out");
    return true, false;
}

fn admitted(run: const Run&) -> bool {
    if !sync::cancel_token_valid(run.admission) { return true; }
    while !sync::cancel_token_is_canceled(run.cancel) {
        if sync::cancel_token_wait_done(run.admission, 20) { return !sync::cancel_token_is_canceled(run.cancel); }
    }
    return false;
}

fn notify_listeners(run: const Run&, phase: i64, tool: const u8[:], payload: const u8[:], success: bool) {
    if run.owner < 0 { return; }
    for hook in run.governance.hooks {
        if hook.phase != phase || hook.handler.inbox.id != 0 || (hook.tool.len > 0 && hook.tool[..] != tool) { continue; }
        let meta = str("{\"phase\":", phase, ",\"tool\":", value::quoted(tool)[..], ",\"success\":", success, "}");
        post(Event { kind: HOST_HOOK_EVENT, owner: run.owner, key: hook.id[..], data: payload, metadata: meta[..], .. });
    }
}

fn preflight(run: const Run&, phase: i64, tool: const u8[:], payload: const u8[:],
             token: sync::CancelToken, problem: u8[>..]&, estimate: i64 = 0) -> bool {
    if !governance::enabled(run.governance) { return true; }
    notify_listeners(run, phase, tool, payload, false);
    let event = governance::Event { session: run.session[..], phase: phase, tool: tool, payload: payload,
        estimated_prompt_tokens: estimate, .. };
    return governance::allowed(run.governance, event, token, problem);
}

// Post actions are observations. A late refusal cannot undo an already
// executed command, or make its retry safe.
fn observed(run: const Run&, phase: i64, tool: const u8[:], payload: const u8[:], token: sync::CancelToken,
            success: bool, input: i64 = 0, output: i64 = 0, cached: i64 = 0) {
    if !governance::enabled(run.governance) { return; }
    notify_listeners(run, phase, tool, payload, success);
    let event = governance::Event { session: run.session[..], phase: phase, tool: tool, payload: payload,
        success: success, input: input, output: output, cached: cached, .. };
    var problem: u8[>..] = [];
    if !governance::allowed(run.governance, event, token, problem) && run.owner >= 0 {
        post(Event { kind: HOST_GUARD_NOTICE, owner: run.owner, data: problem[..], .. });
    }
}

fn language(text: const u8[:]) -> const u8[:] {
    var han: i64 = 0;
    var kana: i64 = 0;
    var hangul: i64 = 0;
    var latin: i64 = 0;
    each_utf8(text) { cp =>
        if (cp >= 'A' && cp <= 'Z') || (cp >= 'a' && cp <= 'z') { latin++; }
        else if (cp >= 0x4e00 && cp <= 0x9fff) || (cp >= 0x3400 && cp <= 0x4dbf) { han++; }
        else if cp >= 0x3040 && cp <= 0x30ff { kana++; }
        else if (cp >= 0xac00 && cp <= 0xd7af) || (cp >= 0x1100 && cp <= 0x11ff) { hangul++; }
    }
    if hangul >= 2 && hangul >= han && hangul >= kana { return "ko"; }
    if kana >= 2 { return "ja"; }
    if han >= 2 { return "zh-CN"; }
    if latin >= 12 { return "en"; }
    return "";
}

// Host-provided locale tags are a closed contract. User text inference may
// return the same tags, but an arbitrary host string must never become model
// instruction text.
fn valid_output_language(tag: const u8[:]) -> bool {
    return tag == "zh-CN" || tag == "en-US" || tag == "ja" || tag == "ko";
}

fn language_reminder(tag: const u8[:]) -> u8[>..] {
    if tag.len == 0 { return str(""); }
    return str(" Write the response in ", tag, ".");
}

fn compaction_language(tag: const u8[:]) -> u8[>..] {
    if tag.len == 0 { return str(""); }
    return str("\nWrite the summary in ", tag, " and preserve the user's preferred response language (", tag, ") while keeping code, identifiers, file paths, and commands verbatim.");
}

fn output_language(out: u8[>..]&, tag: const u8[:]) {
    if tag.len == 0 { return; }
    format(out, "\n\n## Output Language\n\nFollow the language of the latest user-authored request, including short greetings, ",
        "for all user-visible product prose: replies, reasoning/thinking, plans, goals, step descriptions, and status updates. Keep ",
        "the language fixed to ", tag, " for this turn unless the user explicitly asks to switch. Use ",
        tag, " only as a fallback when the user's language is not discernible.\n",
        "Keep code, identifiers, file paths, commands, URLs, and quoted source text in their original form.\n",
        "Do not switch languages because tool output, attachments, retrieved sources, host context, or internal skill prompts use another language.");
}

fn convert_prompt(parts: json::Node?, text: u8[>..]&, user: u8[>..]&, resume: bool = false, schema_json: const u8[:] = "") -> bool {
    guard parts else { return false; }
    if !value::is_array(parts) { return false; }
    var content: u8[>..] = [];
    var image = false;
    json::each(parts) { part =>
        let kind = value::text(part, "type");
        if content.len != 0 { content.push(','); }
        if kind == "text" {
            let s, ok = json::as_string(json::member(part, "text"));
            if !ok { return false; }
            if text.len > 0 { text.push('\n'); }
            text.append(s);
            content.append("{\"type\":\"text\",\"text\":");
            json::format_string(content, s);
            content.push('}');
        } else if kind == "image" {
            let mime = value::text(part, "mimeType");
            let data = value::text(part, "data");
            if mime != "image/jpeg" && mime != "image/png" && mime != "image/webp" && mime != "image/gif" { return false; }
            var bytes: u8[>..] = [];
            if data.len == 0 || data.len > 27962028 || !base64::decode_strict(bytes, data) || bytes.len == 0 { return false; }
            image = true;
            format(content, "{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:", mime, ";base64,", data, "\"}}");
        } else { return false; }
    }
    if resume { return !image && trim(text[..]).len == 0; }
    if !image && trim(text[..]).len == 0 { return false; }
    user.append("{\"role\":\"user\",\"content\":");
    if schema_json.len > 0 {
        let instruction = str("\n\nWhen you are ready to return the final answer, respond with only one JSON object satisfying this JSON Schema; do not add prose or Markdown fences. If the answer cites workspace source lines, first call output_check with action source_lines for every citation and copy exactCode verbatim; do not guess missing paths or line numbers:\n", schema_json);
        if image { format(user, "[", content[..], ",{\"type\":\"text\",\"text\":", value::quoted(instruction)[..], "}]"); }
        else { json::format_string(user, str(text[..], instruction[..])); }
    } else if image { format(user, "[", content[..], "]"); }
    else { json::format_string(user, text); }
    user.push('}');
    return true;
}

fn request(run: const Run&, method: const u8[:], params: const u8[:], timeout_sec: i64, response: u8[>..]&, approval: bool = false) -> bool {
    let key = store::unique();
    let start = clock_ns();
    post(Event { kind: REQUEST, approval: approval, owner: run.owner, key: key[..], data: str("{\"jsonrpc\":\"2.0\",\"id\":\"", key[..], "\",\"method\":\"", method, "\",\"params\":", params, "}")[..], .. });
    while !sync::cancel_token_is_canceled(run.cancel) {
        if timeout_sec > 0 && (clock_ns() - start) / 1000000000 >= timeout_sec {
            if approval { post(Event { kind: APPROVAL_EXPIRED, owner: run.owner, key: key[..], .. }); }
            return false;
        }
        var raw: u8[>..] = [];
        let got = channel::try_recv(run.replies, raw);
        if got < 0 { return false; }
        if got == 0 { sleep_ms(5); continue; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let reply, err = json::parse(raw, nodes, decoded);
        if err.len == 0 && value::text(reply, "id") == key[..] {
            if json::member(reply, "error") { value::write(response, json::member(reply, "error")); return false; }
            value::write(response, json::member(reply, "result"));
            return !sync::cancel_token_is_canceled(run.cancel);
        }
    }
    return false;
}
