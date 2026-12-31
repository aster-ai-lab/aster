// Interoperable JSONL facts. The writer fence and session lease use the
// original lock files. Every irreversible call is preceded by a synced intent.
namespace effects;
import std;
import os;
import json;
import crypto;
import hex;
import aster_os;
import .value;
import .config;
import .store;
import .scope_tree;
import .images;

const INVALID = "fact_log_integrity_invalid";
const BUSY = "session_busy";
const UNAVAILABLE = "fact_store_unavailable";
const UNRESOLVED = "tool_effect_unresolved";

struct Obligation {
    key: u8[..512] = "",
    prepared: u8[..71] = "",
    pending: bool = true,
    unsafe: bool = true,
}

// Monotonic observation windows are comparable within one run only.
struct ObservationWindow {
    source: u8[..256] = "",
    first: i64 = 0,
    last: i64 = 0,
}

fn observed(source: const u8[:], first: i64, last: i64) -> ObservationWindow {
    var window = ObservationWindow { .. };
    if source.len > 0 && source.len <= window.source.cap && first > 0 && last >= first {
        window.source.append(source);
        window.first = first;
        window.last = last;
    }
    return window;
}

fn observed(source: const u8[:], payload: json::Node?) -> ObservationWindow {
    return observed(source, value::number(payload, "observed_from_ns"), value::number(payload, "observed_to_ns"));
}

struct Change {
    offset: i64,
    length: i64,
    kind: i64 = -1,
    mode: i64 = -1,
    hash: u8[..71] = "",
    checked: bool = false,
    observation: ObservationWindow = ObservationWindow { .. },
}

// A checked file need not itself be a mutation. Keep its bytes bound
// to the current run without inventing a path in the effect digest.
struct CheckedDescendant {
    name: u8[..4096] = "",
    bytes: i64 = 0,
    mode: i64 = -1,
    hash: u8[..71] = "",
}

struct ScopeEvent {
    seq: i64,
    kind: u8[..24] = "",
    offset: i64,
    length: i64,
    raw_len: i64,
}

root struct Journal {
    message_seqs: i64[>..] = [],
    scope_events: ScopeEvent[>..] = [],
    scope_data: u8[>..] = [],
    file: u8[>..] = [],
    directory: u8[>..] = [],
    subject: u8[..128] = "",
    pasted: images::Reference[>..] = [],
    run_id: u8[..256] = "",
    owner: u64 = 0,
    writer: u64 = 0,
    seq: i64 = 0,
    bytes: i64 = 0,
    turn: i64 = 0,
    last_context: i64 = -1,
    observer: i64 = -1,
    cycle: i64 = 0,
    // v0.8.2 could advance the identity cycle once between an answered
    // question and the next tool preparation. Keep that legacy window only
    // while replaying the immediate continuation.
    question_compat: bool = false,
    tool_runs: i64 = 0,
    has_scope_events: bool = false,
    checked_read: u8[..4096] = "",
    read_digest: u8[..64] = "",
    state: crypto::Sha256 = crypto::Sha256 { .. },
    pending: Obligation[>..] = [],
    keys: u8[>..] = [],
    background: u8[>..] = [],
    changed: bool = false,
    resumable: bool = false,
    verified: bool = false,
    verified_suite: i64 = -1,
    incomplete: bool = false,
    context: u8[..71] = "",
    engineering: u8[..71] = "",
    standing: u8[>..] = [],
    modified: u8[>..] = [],
    entries: Change[>..] = [],
    descendants: CheckedDescendant[>..] = [],
    previous: u8[..128] = "",
    observations: crypto::Sha256 = crypto::Sha256 { .. },
}

fn digest(domain: const u8[:], raw: const u8[:]) -> u8[>..] {
    var hash = str("sha256:");
    crypto::sha256_hex(str(domain, "\0", raw), hash);
    return hash;
}

fn valid_digest(hash: const u8[:]) -> bool {
    if hash.len != 71 || !starts_with(hash, "sha256:") { return false; }
    for ch in hash[7..] { if !(ch >= '0' && ch <= '9') && !(ch >= 'a' && ch <= 'f') { return false; } }
    return true;
}

fn cut(state: crypto::Sha256) -> u8[>..] {
    var work = state;
    let result = crypto::sha256_final(work);
    var out: u8[>..] = [];
    hex::encode(out, result[..]);
    return out;
}

fn background_exit_proven(payload: json::Node?) -> bool {
    if !value::flag(payload, "process_settled") || !value::flag(payload, "execution_future_released") ||
        !value::flag(payload, "output_facts_retained") { return false; }
    let disposition = value::text(payload, "disposition");
    let basis = value::text(payload, "process_settlement_basis");
    let cancelled, has_cancelled = json::as_bool(json::member(payload, "cancelled"));
    let timeout, has_timeout = json::as_bool(json::member(payload, "timed_out"));
    let output, has_output = json::as_bool(json::member(payload, "output_complete"));
    let exit_code = json::member(payload, "exit_code");
    if !has_cancelled || !has_timeout || !has_output || !exit_code { return false; }
    if disposition == "completed" {
        return basis == "execution_returned" && output && !cancelled && !timeout && value::number(payload, "exit_code", -1) >= 0;
    }
    return basis == "backend_drop_contract" && !output && value::encode(exit_code)[..] == "null" &&
        ((disposition == "cancelled" && cancelled && !timeout) || (disposition == "timed_out" && timeout && !cancelled));
}

fn track_background(log: Journal&, key: const u8[:]) {
    var obligation = Obligation { .. };
    obligation.key.append(key);
    log.pending.push(obligation);
}

// Both live appends and replay must invalidate a foreground check when a
// later background command wrote a different file or could not be observed.
fn fold_background(log: Journal&, payload: json::Node?) {
    let event = value::text(payload, "event");
    if event != "started" && event != "exited" { return; }
    let source = value::text(payload, "source_run");
    let task = value::text(payload, "task_id");
    let key = str("background:", source.len, ":", source, ":", task);
    let pos = find_pending(log, key);
    let bound = task.len > 0 && source.len > 0 && key.len <= 512 && log.pending.len < 4096;
    if event == "started" {
        if !bound || pos >= 0 {
            log.incomplete = true; log.changed = true; log.verified = false;
            return;
        }
        track_background(log, key);
        return;
    }
    let observation = json::member(payload, "effects");
    let list = json::member(observation, "changes");
    let incomplete, present = json::as_bool(json::member(payload, "observation_incomplete"));
    let proved = present && !incomplete && !value::flag(payload, "observation_timed_out") &&
        !value::flag(observation, "budget_exceeded") && background_exit_proven(payload) && value::is_array(list) &&
        value::text(observation, "completeness") == "complete" && value::text(payload, "run") == source;
    // A missing terminal or incomplete read keeps just this task unresolved
    // until explicit reconciliation. Keep the known paths for a later verifier.
    if pos >= 0 { log.pending[pos].pending = !proved; }
    // Older writers recorded only the terminal. Preserve a recoverable
    // obligation when its task and run identify the failed observation.
    else if !proved && bound && value::text(payload, "run") == source { track_background(log, key); }
    else if !proved { log.incomplete = true; }
    let changes = if value::is_array(list) { remember_paths(log, list, observed(source, payload)) } else { 0 };
    if changes > 0 || !proved || log.incomplete {
        log.changed = true;
        log.verified = false;
        log.verified_suite = -1;
    }
    crypto::sha256_update(log.observations, value::encode(observation));
}

fn fold(log: Journal&, kind: const u8[:], key: const u8[:], cause: const u8[:], payload: const u8[:], bytes: i64, parsed: json::Node? = null) {
    log.seq++;
    log.bytes += bytes;
    if kind == "question.answered" { log.question_compat = true; }
    else if kind == "model.turn" && log.question_compat { }
    else if kind != "tool.prepared" { log.question_compat = false; }
    crypto::sha256_update(log.state, str(log.seq, kind, key, cause));
    crypto::sha256_update(log.state, payload);
    crypto::sha256_update(log.state, "\xff");
    if kind == "user.message" {
        if parsed { images::register(log.pasted, parsed); }
        else if find(payload, "\"images\"") >= 0 {
            var nodes: json::Node[>..] = [];
            var decoded: u8[>..] = [];
            let body, issue = json::parse(payload, nodes, decoded);
            if issue.len == 0 { images::register(log.pasted, body); }
        }
        log.turn++;
        log.cycle = 0;
        if !starts_with(key, "run-steer-v1:") { log.tool_runs = 0; }
    }
    if kind == "tool.result" { log.cycle++; }
    if kind == "background.output" {
        if parsed { fold_background(log, parsed); }
        else {
            var nodes: json::Node[>..] = [];
            var decoded: u8[>..] = [];
            let body, issue = json::parse(payload, nodes, decoded);
            if issue.len != 0 { log.incomplete = true; log.changed = true; log.verified = false; }
            else { fold_background(log, body); }
        }
    }
    // Both replay and synced appends pass through fold. Closed scopes still affect context.
    if kind == "scope.open" || kind == "scope.next" || kind == "scope.close" { log.has_scope_events = true; }
    let message = kind == "user.message" || kind == "model.turn" || kind == "tool.result" || kind == "question.answered";
    if message { log.message_seqs.push(log.seq); }
    if kind != "compaction.done" && (!log.has_scope_events || (!message && kind != "tool.prepared" && kind != "scope.open" && kind != "scope.close" && kind != "scope.next")) { return; }
    if parsed || (message && kind != "tool.result") {
        scopetree::project(log, kind, parsed, bytes);
    } else {
        var nodes: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let body, err = json::parse(payload, nodes, strings);
        if err.len == 0 { scopetree::project(log, kind, body, bytes); }
    }
}

fn find_pending(log: const Journal&, key: const u8[:]) -> i64 {
    for item, i in log.pending { if item.pending && item.key[..] == key { return i; } }
    return -1;
}

fn register(log: Journal&, id: const u8[:], payload: const u8[:], dangerous: bool) -> bool {
    let k = digest("aster.code.tool-invocation.v1", id);
    if find_pending(log, k) >= 0 || log.pending.len >= 4096 { return false; }
    var entry = Obligation { unsafe: dangerous, .. };
    entry.key.append(k[..]);
    entry.prepared.append(digest("aster.code.tool-prepared-digest.v1", payload)[..]);
    log.pending.push(entry);
    return true;
}

fn unresolved(log: const Journal&) -> u8[>..] {
    var entries: Obligation[>..] = [];
    for item in log.pending { if item.pending && item.unsafe { entries.push(copy(item)); } }
    sort(entries[..]) { a, b => compare(a.key, b.key) < 0 }
    var out = str("[");
    for item in entries {
        if out.len > 1 { out.push(','); }
        json::format_string(out, item.key);
    }
    out.push(']');
    return out;
}

fn reconciliation(sid: const u8[:], ids: const u8[:], workspace_digest: const u8[:], now: i64) -> u8[>..] {
    // Sorted by field name as in the checkpoint canonical JSON codec.
    return str("{\"operator_action\":\"user_acknowledged_workspace_state\",\"reconciled_at_ms\":", now,
        ",\"reconciled_obligations\":", ids, ",\"schema\":\"aster.code.effect-reconciled.v1\",\"session_id\":", value::quoted(sid)[..],
        ",\"thread_id\":", value::quoted(sid)[..], ",\"workspace_digest\":", value::quoted(workspace_digest)[..], "}");
}

fn reconcile_key(payload: const u8[:]) -> u8[>..] {
    return str("effect-reconciled:", digest("aster.code.effect-reconciled.identity.v1", payload)[..]);
}

fn acknowledge(log: Journal&, key: const u8[:], payload: json::Node?) -> bool {
    let ids = json::member(payload, "reconciled_obligations");
    guard ids else { return false; }
    let stamp = value::number(payload, "reconciled_at_ms");
    let workspace = value::text(payload, "workspace_digest");
    if !value::is_array(ids) || !valid_digest(workspace) || stamp <= 0 ||
        value::text(payload, "schema") != "aster.code.effect-reconciled.v1" ||
        value::text(payload, "operator_action") != "user_acknowledged_workspace_state" ||
        value::text(payload, "session_id") != log.subject[..] || value::text(payload, "thread_id") != log.subject[..] { return false; }
    let expected = reconciliation(log.subject, value::encode(ids), workspace, stamp);
    if reconcile_key(expected)[..] != key { return false; }
    var previous: u8[>..] = [];
    json::each(ids) { node =>
        let k, valid = json::as_string(node);
        if !valid || k.len == 0 || k.len > 512 || compare(k, previous[..]) <= 0 { return false; }
        let pos = find_pending(log, k);
        if pos < 0 { return false; }
        log.pending[pos].pending = false;
        // The operator accepted a replacement workspace baseline. A later
        // prompt must not automatically replay a stale background start.
        if starts_with(k, "background:") { log.resumable = false; }
        previous.clear();
        previous.append(k);
    }
    return previous.len > 0;
}

fn validate_tool(log: Journal&, kind: const u8[:], payload: json::Node?) -> bool {
    if kind == "tool.prepared" {
        let item = json::member(payload, "prepared");
        let id = json::member(item, "identity");
        let policy = value::text(item, "recovery");
        let cycle = value::number(id, "cycle", -1);
        if value::text(item, "schema") != "aster.code.tool-prepared.v1" || value::text(item, "tool_name").len == 0 ||
            value::number(id, "turn") != log.turn || !valid_tool_cycle(log, cycle) ||
            value::number(id, "batch_index", -1) < 0 || value::text(id, "tool_call_id").len == 0 ||
            !valid_digest(value::text(item, "original_args_digest")) || !valid_digest(value::text(item, "effective_args_digest")) ||
            (policy != "replay_safe" && policy != "never_replay" && policy != "query_status" && policy != "idempotency_key") { return false; }
        return register(log, value::encode(id), value::encode(item), policy != "replay_safe");
    }
    let receipt = json::member(payload, "receipt");
    guard receipt else { return true; }
    let id = json::member(receipt, "identity");
    let k = digest("aster.code.tool-invocation.v1", value::encode(id));
    let pos = find_pending(log, k);
    let outcome = value::text(receipt, "outcome");
    if pos < 0 || value::text(receipt, "schema") != "aster.code.tool-result.v1" ||
        value::text(id, "tool_call_id") != value::text(payload, "toolCallId") ||
        value::text(receipt, "prepared_digest") != log.pending[pos].prepared[..] ||
        (outcome != "succeeded" && outcome != "failed" && outcome != "denied" && outcome != "cancelled" && outcome != "unknown") ||
        value::flag(payload, "ok") != (outcome == "succeeded") { return false; }
    if outcome != "unknown" { log.pending[pos].pending = false; }
    let observation = json::member(receipt, "effects");
    if log.keys.len > 0 { log.keys.push(','); }
    json::format_string(log.keys, k);
    if observation {
        let source = value::text(json::member(id, "admission"), "run_id");
        let count = remember_changes(log, observation, observed(source, payload));
        log.changed = log.changed || count > 0 || value::text(observation, "completeness") == "incomplete";
        crypto::sha256_update(log.observations, value::encode(observation));
    }
    return true;
}

fn valid_tool_cycle(log: const Journal&, cycle: i64) -> bool {
    return cycle == log.cycle || (log.question_compat && cycle == log.cycle + 1);
}

// An interrupted or rejected run leaves receipts without turn.complete.
// Save their mutation identity before the next user input resets the
// per-turn counters. A steering message never starts a new window.
fn carry_mutations(log: Journal&) {
    if log.changed && !log.verified {
        let digest = current_digest(log);
        log.previous.clear();
        log.previous.append(digest[..]);
    }
}

fn decode(log: Journal&, line: const u8[:]) -> bool {
    if line.len == 0 || line.len > 16777216 { return false; }
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let entry, err = json::parse(line, nodes, buf);
    let kind = value::text(entry, "type");
    let key = value::text(entry, "key");
    let cause = value::text(entry, "cause");
    let body = json::member(entry, "payload");
    if err.len != 0 || kind.len == 0 || key.len == 0 || !body || value::number(entry, "seq") != log.seq + 1 { return false; }
    var reset_ledger = false;
    if kind == "user.message" || kind == "tool.result" || kind == "context.compacted" {
        log.resumable = true;
    } else if kind == "model.turn" {
        let input = value::number(body, "prompt_tokens");
        if input > 0 { log.last_context = input; }
        let action = value::text(body, "kind");
        let confirmation = value::flag(json::member(body, "call"), "needs_confirmation");
        log.resumable = (action == "tool" && !confirmation) || action == "compact";
    } else if kind == "model.failed" {
        let status = value::number(body, "http_status", -1);
        if status < 400 || status > 599 { return false; }
        log.resumable = false;
    } else if kind == "turn.complete" || kind == "turn.yielded" { log.resumable = false; }
    if kind == "aster.standing-context" {
        let context = value::text(body, "context");
        let digest = value::text(body, "digest");
        if !valid_digest(digest) || !valid_digest(context) || (log.context.len > 0 && log.context[..] != context) { return false; }
        if log.context.len == 0 { log.context.append(context); }
        log.standing.append(digest);
        log.standing.push('\n');
    } else if kind == "aster.work-policy.admitted" {
        let hash = value::text(body, "digest");
        let schema = value::text(body, "schema");
        let content = value::encode(json::member(body, "policy"));
        if log.engineering.len != 0 || schema != "aster.code.work-policy.v1" || value::text(body, "thread_id") != log.subject[..] ||
            digest(schema, str("[", value::quoted(schema)[..], ",", content[..], "]"))[..] != hash { return false; }
        log.engineering.append(hash);
    } else if kind == "tool.prepared" || kind == "tool.result" {
        if !validate_tool(log, kind, body) { return false; }
        if kind == "tool.prepared" { log.question_compat = false; }
        if kind == "tool.result" {
            let count, supplied = json::as_bool(json::member(body, "count_run"));
            if count || (!supplied && value::flag(body, "ok")) { log.tool_runs++; }
        }
    } else if kind == "effect.reconciled" {
        if !acknowledge(log, key, body) { return false; }
    } else if kind == "scope.open" {
        if value::text(body, "schema") != "aster.code.scope-open.v1" || value::text(body, "scope_id").len == 0 { return false; }
    } else if kind == "scope.close" {
        if value::text(body, "schema") != "aster.code.scope-close.v1" || value::text(body, "scope_id").len == 0 { return false; }
    } else if kind == "scope.next" {
        if value::text(body, "schema") != "aster.code.scope-next.v1" || !json::member(body, "closed") || !json::member(body, "opened") { return false; }
    } else if kind == "turn.complete" || kind == "turn.yielded" {
        let terminal = value::text(body, "terminal");
        let digest = value::text(body, "effect_digest");
        if terminal == "unverified" && digest.len > 0 && digest.len <= log.previous.cap {
            log.previous.clear();
            log.previous.append(digest);
        } else if terminal == "verified" && unresolved(log)[..] == "[]" {
            log.previous.clear();
            reset_ledger = true;
        }
        let freeze = json::member(body, "log_cut");
        if freeze && (value::number(freeze, "seq", -1) != log.seq ||
            value::text(freeze, "digest") != cut(log.state)[..] || value::number(body, "log_byte_len", -1) != log.bytes) { return false; }
    }
    let settled = kind == "turn.complete" && unresolved(log)[..] == "[]";
    fold(log, kind, key, cause, value::encode(body), line.len + 1, body);
    let fresh = kind == "user.message" && !starts_with(key, "run-steer-v1:");
    if fresh {
        carry_mutations(log);
        log.keys.clear();
        log.background.clear();
        log.changed = false;
        log.verified = false;
        log.verified_suite = -1;
        log.observations = crypto::sha256_init();
    }
    if settled { log.pending.clear(); log.changed = false; }
    if reset_ledger { log.entries.clear(); log.modified.clear(); log.incomplete = false; }
    return true;
}

fn fence(dir: const u8[:], name: const u8[:]) -> u64 {
    let file = config::join_path(dir, name);
    if stat_kind(file, false) == 0 && !append_file(file, "") { return 0; }
    let handle = filelock::acquire(file, true);
    if handle == 0 { return 0; }
    // On macOS exFAT, chmod before lock acquisition can reassign the synthetic
    // inode or fail on non-POSIX volumes; only the lock owner adjusts mode.
    chmod(file, 384);
    return handle;
}

fn close(log: Journal&) {
    filelock::release(log.writer);
    filelock::release(log.owner);
    log.writer = 0;
    log.owner = 0;
}

// The run-owner lease fences a competing execution until final settlement.
// Readers can freeze the journal between appends even while a tool or an
// approval request is outstanding.
fn allow_readers(log: Journal&) {
    filelock::release(log.writer);
    log.writer = 0;
}

fn open(log: Journal&, dir: const u8[:], sid: const u8[:]) -> const u8[:] {
    if !store::valid_id(sid) || stat_kind(dir, false) != 2 { return UNAVAILABLE; }
    log.owner = fence(dir, str("run-owner-", sid, ".lock"));
    if log.owner == 0 { return BUSY; }
    log.writer = fence(dir, "writer.lock");
    if log.writer == 0 { close(log); return BUSY; }
    let problem = inspect(log, dir, sid);
    if problem.len > 0 { close(log); }
    return problem;
}

// A status read takes no run lease and never creates lock files. An
// incomplete concurrent append yields an unknown status, never idle.
fn inspect(log: Journal&, dir: const u8[:], sid: const u8[:]) -> const u8[:] {
    if !store::valid_id(sid) || stat_kind(dir, false) != 2 { return UNAVAILABLE; }
    log.file.append(config::join_path(dir, str(sid, ".jsonl")));
    log.directory.append(dir);
    log.subject.append(sid);
    log.run_id.append(str("run-", store::unique()[..]));
    var raw: u8[>..] = [];
    if !store::read_bounded(log.file, 67108864, raw) { return UNAVAILABLE; }
    var pos = 0;
    for ch, i in raw {
        if ch == '\n' {
            if !decode(log, raw[pos..i]) { return INVALID; }
            pos = i + 1;
        }
    }
    if pos != raw.len || log.bytes != raw.len { return INVALID; }
    return "";
}

fn append(log: Journal&, kind: const u8[:], key: const u8[:], cause: const u8[:], body: const u8[:], durable: bool = true) -> bool {
    if log.owner == 0 { return false; }
    let transient = log.writer == 0;
    if transient { log.writer = fence(log.directory, "writer.lock"); }
    defer { if transient { allow_readers(log); } }
    if log.writer == 0 || log.owner == 0 || body.len > 16776000 || stat_kind(log.file, false) != 1 ||
        stat_size(log.file, false) != log.bytes { return false; }
    let parent = if cause.len == 0 { str("null") } else { value::quoted(cause) };
    let entry = str("{\"seq\":", log.seq + 1, ",\"type\":", value::quoted(kind)[..], ",\"key\":", value::quoted(key)[..],
        ",\"cause\":", parent[..], ",\"payload\":", body, "}\n");
    if entry.len > 67108864 - log.bytes || !append_file(log.file, entry) || (durable && !sync_file(log.file)) ||
        stat_size(log.file, false) != log.bytes + entry.len { return false; }
    fold(log, kind, key, cause, body, entry.len);
    return true;
}

fn path_of(log: const Journal&, change: const Change&) -> const u8[:] {
    return log.modified[change.offset..change.offset + change.length];
}

// Hash typed, final workspace identities in path order, independently of
// invocation order. The v1 framing is shared with the original mutation ledger.
fn current_digest(log: const Journal&) -> u8[>..] {
    let canonical = effect_state(log);
    if canonical.len == 64 { return canonical; }
    return cut(log.observations);
}

fn effect_state(log: const Journal&) -> u8[>..] {
    if log.incomplete || log.entries.len == 0 { return str(""); }
    var order: i64[>..] = [];
    for _, i in log.entries { order.push(i); }
    sort(order[..]) { a, b => compare(path_of(log, log.entries[a]), path_of(log, log.entries[b])) < 0 }
    var raw = str("aster.code.workspace-effect-state.v1\0");
    for i in order {
        let entry = log.entries[i];
        let path = path_of(log, entry);
        if entry.kind < 0 || entry.kind > 2 || (entry.kind == 1 && !valid_digest(entry.hash)) { return str(""); }
        let kind = if entry.kind == 0 { "missing" } else if entry.kind == 2 { "directory" } else { "file" };
        raw.push(1);
        format(raw, path.len, ":", path, kind.len, ":", kind);
        if entry.mode < 0 { raw.push(0); }
        else {
            if entry.mode > 4294967295 { return str(""); }
            raw.push(1);
            for shift in [24, 16, 8, 0] { raw.push(((entry.mode >> shift) & 255) as u8); }
        }
        if entry.hash.len == 0 { raw.push(0); }
        else { raw.push(1); format(raw, entry.hash.len, ":", entry.hash[..]); }
    }
    var hash: u8[>..] = [];
    crypto::sha256_hex(raw, hash);
    return hash;
}

fn entry_index(log: const Journal&, path: const u8[:]) -> i64 {
    for c, i in log.entries { if path_of(log, c) == path { return i; } }
    return -1;
}

fn clear_directory_checks(log: Journal&) {
    log.descendants.clear();
    for entry, i in log.entries {
        if entry.kind == 2 { log.entries[i].checked = false; }
    }
}

// Bind evidence to the last observed content at each path. A later write to
// one file invalidates its check even when the filename did not change.
fn remember_changes(log: Journal&, observation: json::Node?, window: ObservationWindow = ObservationWindow { .. }) -> i64 {
    let list = json::member(observation, "changes");
    if !list || value::text(observation, "completeness") != "complete" {
        log.incomplete = true;
        log.verified = false;
        return 0;
    }
    return remember_paths(log, list, window);
}

fn remember_paths(log: Journal&, list: json::Node?, window: ObservationWindow) -> i64 {
    if !list { return 0; }
    var count = 0;
    json::each(list) { item =>
        count++;
        let path = value::text(item, "path");
        let after = json::member(item, "after");
        if path.len == 0 || path.len > 4096 || contains(path, '\n') || contains(path, 0) ||
            log.modified.len + path.len + 1 > 1048576 || log.entries.len >= 4096 {
            log.incomplete = true;
            log.verified = false;
            return count;
        }
        var index = entry_index(log, path);
        if index < 0 {
            index = log.entries.len;
            log.entries.push(Change { offset: log.modified.len, length: path.len, .. });
            log.modified.append(path);
            log.modified.push('\n');
        }
        let previous = log.entries[index];
        let prior = previous.observation;
        let same_run = window.first > 0 && window.source[..] == prior.source[..];
        // A late tail must not roll a path back to an earlier observation.
        if same_run && window.last < prior.first {
            count--;
        } else {
            var entry = previous;
            entry.observation = window;
            entry.hash.clear();
            entry.checked = false;
            let kind = value::text(after, "kind");
            entry.kind = if kind == "file" { 1 } else if kind == "directory" { 2 } else if kind == "missing" { 0 } else { -1 };
            entry.mode = value::number(after, "mode", -1);
            let content = value::text(after, "content_digest");
            if value::text(after, "kind") == "file" && valid_digest(content) { entry.hash.append(content); }
            if same_run && window.first <= prior.last {
                // Overlapping reads do not establish an order for different bytes.
                if previous.kind != entry.kind || previous.mode != entry.mode || previous.hash[..] != entry.hash[..] {
                    entry.kind = -1;
                    entry.hash.clear();
                }
                entry.observation.first = max(prior.first, window.first);
                entry.observation.last = max(prior.last, window.last);
            }
            log.entries[index] = entry;
        }
    }
    return count;
}
