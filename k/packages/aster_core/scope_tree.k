// Fact-log-driven subtask scope tree, LIFO KV-cache-safe context compiler,
// node context pressure and compaction lineage barrier.
// Transition gates, prefix safety and pressure tiers call the SMT-verified
// functions in policy.k directly.
namespace scopetree;
import std;
import json;
import crypto;
import .policy;
import .value;
import .effect_log;
import .turn;

const OPEN_KIND = "scope.open";
const CLOSE_KIND = "scope.close";
const NEXT_KIND = "scope.next";

const OPEN_SCHEMA = "aster.code.scope-open.v1";
const CLOSE_SCHEMA = "aster.code.scope-close.v1";
const NEXT_SCHEMA = "aster.code.scope-next.v1";
const BARRIER_SCHEMA = "aster.code.compact-barrier.v1";
const SNAPSHOT_SCHEMA = "aster.code.scope-tree-snapshot.v1";
const DIGEST_DOMAIN = "aster.code.scope-effect.v1";

const MAX_DEPTH = 8;
const STATUS_OPEN = 1;
const STATUS_CLOSED = 2;

struct Node {
    id: u8[..64] = "",
    parent: u8[..64] = "",
    depth: i64 = 0,
    status: i64 = 0,
    open_seq: i64 = 0,
    close_seq: i64 = 0,
    summary_start: i64 = 0,
    summary_len: i64 = 0,
    memory_start: i64 = 0,
    memory_len: i64 = 0,
    digest: u8[..71] = "",
    paths_start: i64 = 0,
    paths_len: i64 = 0,
    fails_start: i64 = 0,
    fails_len: i64 = 0,
    incomplete: bool = false,
    invalid_evidence: bool = false,
    verified: bool = false,
    node_tokens: i64 = 0,
    observed_bytes: i64 = 0,
}

struct Prepared {
    id: u8[..512] = "",
    tool: u8[..128] = "",
    digest: u8[..71] = "",
}

root struct Tree {
    next_event: i64 = 0,
    nodes: Node[>..] = [],
    stack: i64[..16] = [],
    next_ordinal: i64 = 1,
    has_unresolved_unsafe: bool = false,
    last_barrier_cut: i64 = 0,
    text: u8[>..] = [],
    paths: u8[>..] = [],
    fails: u8[>..] = [],
    active_paths: u8[>..] = [],
    active_fails: u8[>..] = [],
    prepared: Prepared[>..] = [],
    unverified_digests: u8[>..] = [],
}

fn is_scope_tool(name: const u8[:]) -> bool {
    return name == "scope_open" || name == "scope_close" || name == "scope_next";
}

fn find_node(tree: const Tree&, id: const u8[:]) -> i64 {
    for node, i in tree.nodes {
        if node.id[..] == id { return i; }
    }
    return -1;
}

fn active_index(tree: const Tree&) -> i64 {
    if tree.stack.len == 0 { return -1; }
    return tree.stack[tree.stack.len - 1];
}

fn active_id(tree: const Tree&) -> const u8[:] {
    let idx = active_index(tree);
    if idx < 0 { return ""; }
    return tree.nodes[idx].id[..];
}

fn parse_ordinal(id: const u8[:]) -> i64 {
    if !starts_with(id, "s_") || id.len <= 2 { return 0; }
    var n = 0;
    for ch in id[2..] {
        if ch < '0' || ch > '9' { return 0; }
        if n > 100000000 { return 0; }
        n = n * 10 + (ch - '0');
    }
    return n;
}

fn next_scope_id(tree: const Tree&) -> u8[>..] {
    let ord = if tree.next_ordinal < 1 { 1 } else { tree.next_ordinal };
    return str("s_", ord);
}

fn append_text(tree: Tree&, raw: const u8[:], start: i64&, length: i64&) {
    start = tree.text.len;
    tree.text.append(raw);
    length = raw.len;
}

fn node_summary(tree: const Tree&, idx: i64) -> const u8[:] {
    let n = tree.nodes[idx];
    return tree.text[n.summary_start..n.summary_start + n.summary_len];
}

fn node_memory(tree: const Tree&, idx: i64) -> const u8[:] {
    let n = tree.nodes[idx];
    return tree.text[n.memory_start..n.memory_start + n.memory_len];
}

fn node_paths(tree: const Tree&, idx: i64) -> const u8[:] {
    let n = tree.nodes[idx];
    if n.status == STATUS_OPEN { return tree.active_paths[n.paths_start..n.paths_start + n.paths_len]; }
    return tree.paths[n.paths_start..n.paths_start + n.paths_len];
}

fn node_fails(tree: const Tree&, idx: i64) -> const u8[:] {
    let n = tree.nodes[idx];
    if n.status == STATUS_OPEN { return tree.active_fails[n.fails_start..n.fails_start + n.fails_len]; }
    return tree.fails[n.fails_start..n.fails_start + n.fails_len];
}

fn join_sorted_lines(raw: const u8[:], out: u8[>..]&) {
    var starts: i64[>..] = [];
    var ends: i64[>..] = [];
    var pos = 0;
    for ch, i in raw {
        if ch == '\n' {
            if i > pos { starts.push(pos); ends.push(i); }
            pos = i + 1;
        }
    }
    if pos < raw.len { starts.push(pos); ends.push(raw.len); }
    var order: i64[>..] = [];
    for _, i in starts { order.push(i); }
    sort(order[..]) { a, b => compare(raw[starts[a]..ends[a]], raw[starts[b]..ends[b]]) < 0 }
    var prev_start = -1;
    var prev_end = -1;
    for idx in order {
        let s = starts[idx];
        let e = ends[idx];
        if prev_start >= 0 && raw[s..e] == raw[prev_start..prev_end] { continue; }
        if out.len > 0 { out.push('\n'); }
        out.append(raw[s..e]);
        prev_start = s;
        prev_end = e;
    }
}

// Compute canonical SHA-256 effect digest matching Rust `compute_effect_digest` byte-for-byte.
// `changed_lines` and `failed_lines` are newline-separated lists.
fn effect_digest(scope_id: const u8[:], changed_lines: const u8[:], failed_lines: const u8[:]) -> u8[>..] {
    var paths: u8[>..] = [];
    var fails: u8[>..] = [];
    join_sorted_lines(changed_lines, paths);
    join_sorted_lines(failed_lines, fails);
    return canonical_digest(scope_id, paths, fails);
}

fn canonical_digest(scope_id: const u8[:], paths: const u8[:], fails: const u8[:]) -> u8[>..] {
    if paths.len == 0 && fails.len == 0 { return str(""); }
    var canonical: u8[>..] = [];
    format(canonical, DIGEST_DOMAIN, "\n", scope_id, "\n", paths[..], "\n--\n", fails[..]);
    var out = str("sha256:");
    crypto::sha256_hex(canonical[..], out);
    return out;
}

fn apply_open_node(tree: Tree&, id: const u8[:], parent: const u8[:], depth: i64, summary: const u8[:], open_seq: i64) {
    let ord = parse_ordinal(id);
    if ord >= tree.next_ordinal { tree.next_ordinal = ord + 1; }
    var idx = find_node(tree, id);
    if idx >= 0 {
        if tree.nodes[idx].status != STATUS_OPEN { return; }
    } else {
        var n = Node { depth: depth, status: STATUS_OPEN, open_seq: open_seq, .. };
        let outer = active_index(tree);
        if outer >= 0 {
            n.paths_start = tree.nodes[outer].paths_start + tree.nodes[outer].paths_len;
            n.fails_start = tree.nodes[outer].fails_start + tree.nodes[outer].fails_len;
        }
        n.id.append(id[..min(id.len, n.id.cap)]);
        n.parent.append(parent[..min(parent.len, n.parent.cap)]);
        append_text(tree, summary, n.summary_start, n.summary_len);
        idx = tree.nodes.len;
        tree.nodes.push(n);
    }
    var on_stack = false;
    for s in tree.stack { if s == idx { on_stack = true; } }
    if !on_stack && tree.stack.len < tree.stack.cap { tree.stack.push(idx); }
}

fn json_string_array_to_lines(arr: json::Node?, out: u8[>..]&) {
    guard arr else { return; }
    if !value::is_array(arr) { return; }
    json::each(arr) { item =>
        let text, ok = json::as_string(item);
        if ok && text.len > 0 {
            if out.len > 0 { out.push('\n'); }
            out.append(text);
        }
    }
}

fn apply_close_node(tree: Tree&, body: json::Node?, fact_seq: i64) {
    let id = value::text(body, "scope_id");
    let idx = find_node(tree, id);
    if idx < 0 || idx != active_index(tree) { return; }
    let memory = value::text(body, "memory");
    let dig = value::text(body, "effect_digest");
    var paths: u8[>..] = [];
    var fails: u8[>..] = [];
    json_string_array_to_lines(json::member(body, "changed_paths"), paths);
    json_string_array_to_lines(json::member(body, "failed_receipts"), fails);
    var n = tree.nodes[idx];
    n.status = STATUS_CLOSED;
    n.close_seq = fact_seq;
    append_text(tree, memory, n.memory_start, n.memory_len);
    n.digest.clear();
    n.digest.append(dig[..min(dig.len, n.digest.cap)]);
    n.paths_start = tree.paths.len;
    tree.paths.append(paths[..]);
    n.paths_len = paths.len;
    n.fails_start = tree.fails.len;
    tree.fails.append(fails[..]);
    n.fails_len = fails.len;
    n.verified = value::flag(body, "verified");
    n.node_tokens = value::number(body, "node_tokens", 0);
    tree.nodes[idx] = n;
    for i in tree.stack.len {
        if tree.stack[i] == idx {
            while tree.stack.len > i { tree.stack.pop(); }
            break;
        }
    }
    if dig.len > 0 && !n.verified && find(tree.unverified_digests[..], dig) < 0 {
        if tree.unverified_digests.len > 0 { tree.unverified_digests.push('\n'); }
        tree.unverified_digests.append(dig);
    }
}

fn receipt_paths(observation: json::Node?, out: u8[>..]&) -> bool {
    for field in ["changes", "paths"] {
        let entries = json::member(observation, field);
        if !entries { continue; }
        if !value::is_array(entries) { return false; }
        json::each(entries) { item =>
            let literal, _ = json::as_string(item);
            let path = if field == "changes" { value::text(item, "path") } else { literal };
            if path.len == 0 || path.len > 4096 || contains(path, '\n') || contains(path, 0) { return false; }
            if out.len > 0 { out.push('\n'); }
            out.append(path);
        }
    }
    return true;
}

fn receipt_id(body: json::Node?, receipt: json::Node?) -> const u8[:] {
    let id = value::text(json::member(receipt, "identity"), "tool_call_id");
    if id.len > 0 { return id; }
    let legacy = value::text(receipt, "call_id");
    if legacy.len > 0 { return legacy; }
    let call = value::text(body, "toolCallId");
    return if call.len > 0 { call } else { value::text(body, "call_id") };
}

// Keep just typed evidence for replay. Never parse arbitrary tool output or
// metadata as a change, receipt identity or proof of success.
fn project_result(body: json::Node?) -> u8[>..] {
    let receipt = json::member(body, "receipt");
    let observation = if receipt { json::member(receipt, "effects") } else { json::member(body, "effects") };
    if !receipt && !observation { return str("{}"); }
    var paths: u8[>..] = [];
    var out = str("{\"receipt\":{\"tool\":", value::quoted(value::text(receipt, "tool"))[..],
        ",\"call_id\":", value::quoted(receipt_id(body, receipt))[..],
        ",\"prepared_digest\":", value::quoted(value::text(receipt, "prepared_digest"))[..],
        ",\"exit_code\":", value::number(receipt, "exit_code", 0),
        ",\"outcome\":", value::quoted(value::text(receipt, "outcome"))[..],
        ",\"effects\":{\"completeness\":", value::quoted(value::text(observation, "completeness"))[..], ",\"paths\":");
    if receipt_paths(observation, paths) { lines_to_json_array(paths, out); }
    else { out.append("null"); } // A malformed path list must still fail on replay.
    out.append("}}}");
    return out;
}

// An open child starts just after its parent's slice. Once the child has
// closed, the parent or its next sibling reuses that tail of the arena.
fn append_lines(arena: u8[>..]&, start: i64, length: i64&, lines: const u8[:]) {
    if lines.len == 0 { return; }
    var pos = start + length;
    if length > 0 {
        if pos < arena.len { arena[pos] = '\n'; } else { arena.push('\n'); }
        pos++;
    }
    let n = min(lines.len, arena.len - pos);
    for i in n { arena[pos + i] = lines[i]; }
    arena.append(lines[n..]);
    length = pos + lines.len - start;
}

fn observe_prepared(tree: Tree&, body: json::Node?) {
    let prepared = json::member(body, "prepared");
    let id = value::text(json::member(prepared, "identity"), "tool_call_id");
    let tool = value::text(prepared, "tool_name");
    var item = Prepared { .. };
    if id.len == 0 || id.len > item.id.cap || tool.len == 0 || tool.len > item.tool.cap { return; }
    item.id.append(id);
    item.tool.append(tool);
    item.digest.append(effects::digest("aster.code.tool-prepared-digest.v1", value::encode(prepared))[..]);
    tree.prepared.push(item);
}

fn observe_result(tree: Tree&, idx: i64, body: json::Node?) {
    let receipt = json::member(body, "receipt");
    let id = receipt_id(body, receipt);
    let hash = value::text(receipt, "prepared_digest");
    var tool = str(value::text(receipt, "tool"));
    for item, i in tree.prepared {
        if item.id[..] != id || (hash.len > 0 && item.digest[..] != hash) { continue; }
        tool = str(item.tool[..]);
        tree.prepared[i] = tree.prepared[tree.prepared.len - 1];
        tree.prepared.pop();
        break;
    }
    if idx < 0 { return; }
    let observation = if receipt { json::member(receipt, "effects") } else { json::member(body, "effects") };
    var n = tree.nodes[idx];
    var paths: u8[>..] = [];
    if !receipt_paths(observation, paths) { n.invalid_evidence = true; }
    append_lines(tree.active_paths, n.paths_start, n.paths_len, paths);
    if value::text(observation, "completeness") == "incomplete" { n.incomplete = true; }
    let outcome = value::text(receipt, "outcome");
    if (outcome.len > 0 && outcome != "succeeded") || value::number(receipt, "exit_code", 0) != 0 {
        if id.len == 0 || contains(id, '\n') || contains(tool, '\n') || contains(id, 0) || contains(tool, 0) {
            n.invalid_evidence = true;
        } else {
            let label = str(if tool.len > 0 { tool[..] } else { "tool" }, ":", id);
            append_lines(tree.active_fails, n.fails_start, n.fails_len, label);
        }
    }
    tree.nodes[idx] = n;
}

fn fold_fact(tree: Tree&, seq: i64, kind: const u8[:], body: json::Node?, raw_len: i64) {
    if kind == OPEN_KIND {
        if value::text(body, "schema") != OPEN_SCHEMA { return; }
        let open_seq = value::number(body, "open_seq", seq);
        apply_open_node(tree, value::text(body, "scope_id"), value::text(body, "parent_id"),
            value::number(body, "depth", 1), value::text(body, "summary"), if open_seq > 0 { open_seq } else { seq });
        return;
    }
    if kind == CLOSE_KIND {
        if value::text(body, "schema") != CLOSE_SCHEMA { return; }
        apply_close_node(tree, body, seq);
        return;
    }
    if kind == NEXT_KIND {
        if value::text(body, "schema") != NEXT_SCHEMA { return; }
        let closed = json::member(body, "closed");
        let opened = json::member(body, "opened");
        if closed { apply_close_node(tree, closed, seq); }
        if opened {
            let open_seq = value::number(opened, "open_seq", seq);
            apply_open_node(tree, value::text(opened, "scope_id"), value::text(opened, "parent_id"),
                value::number(opened, "depth", 1), value::text(opened, "summary"), if open_seq > 0 { open_seq } else { seq });
        }
        return;
    }
    if kind == "compaction.done" {
        let barrier = json::member(body, "barrier");
        if barrier && value::text(barrier, "schema") == BARRIER_SCHEMA {
            tree.last_barrier_cut = value::number(barrier, "cut_seq", seq);
            tree.stack.clear();
            let stack_arr = json::member(barrier, "active_stack");
            if stack_arr && value::is_array(stack_arr) {
                json::each(stack_arr) { item =>
                    let oseq = value::number(item, "open_seq", seq);
                    apply_open_node(tree, value::text(item, "scope_id"), value::text(item, "parent_id"),
                        value::number(item, "depth", 1), value::text(item, "summary"), if oseq > 0 { oseq } else { seq });
                }
            }
            let unv = json::member(barrier, "unverified_digests");
            if unv && value::is_array(unv) {
                json::each(unv) { item =>
                    let dig, ok = json::as_string(item);
                    if ok && dig.len > 0 && find(tree.unverified_digests[..], dig) < 0 {
                        if tree.unverified_digests.len > 0 { tree.unverified_digests.push('\n'); }
                        tree.unverified_digests.append(dig);
                    }
                }
            }
        }
        return;
    }
    let idx = active_index(tree);
    if idx >= 0 && kind == "tool.prepared" { observe_prepared(tree, body); }
    if kind == "tool.result" { observe_result(tree, idx, body); }
    if idx >= 0 && (kind == "tool.result" || kind == "user.message" || kind == "model.turn") {
        tree.nodes[idx].observed_bytes += max(0, raw_len);
    }
}

// A summary and the automatic compactor's instruction are protected head
// messages. Kept messages retain their original fact positions across cuts.
fn build_message_seqs(seqs: i64[>..]&, body: json::Node?) {
    var kept = 0;
    let parts = json::member(body, "kept");
    if parts && value::is_array(parts) { json::each(parts) { _ => kept++; } }
    var tail: i64[>..] = [];
    if kept <= seqs.len { tail.append(seqs[seqs.len - kept..]); }
    seqs.clear();
    seqs.push(0);
    if json::member(body, "overflow_recovery") { seqs.push(0); }
    seqs.append(tail[..]);
}

// The Journal owns the validated stream. Index only scope inputs, never
// copy the transcript or tool stdout into the secondary projection.
fn project(log: effects::Journal&, kind: const u8[:], body: json::Node?, bytes: i64) {
    if kind == "compaction.done" { build_message_seqs(log.message_seqs, body); }
    if !log.has_scope_events { return; }
    let start = log.scope_data.len;
    if kind == "tool.result" { log.scope_data.append(project_result(body)[..]); }
    else if kind == "compaction.done" {
        log.scope_data.append("{\"barrier\":");
        value::write(log.scope_data, json::member(body, "barrier"));
        log.scope_data.push('}');
    } else if starts_with(kind, "scope.") || kind == "tool.prepared" { value::write(log.scope_data, body); }
    var event = effects::ScopeEvent { seq: log.seq, offset: start, length: log.scope_data.len - start, raw_len: bytes - 1, .. };
    event.kind.append(kind);
    log.scope_events.push(event);
}

fn refresh(log: const effects::Journal&, tree: Tree&) -> bool {
    tree.has_unresolved_unsafe = effects::unresolved(log)[..] != "[]";
    while tree.next_event < log.scope_events.len {
        let event = log.scope_events[tree.next_event];
        if event.length == 0 {
            let idx = active_index(tree);
            if idx >= 0 && event.kind[..] != "question.answered" { tree.nodes[idx].observed_bytes += event.raw_len; }
        } else {
            var nodes: json::Node[>..] = [];
            var strings: u8[>..] = [];
            let body, error = json::parse(log.scope_data[event.offset..event.offset + event.length], nodes, strings);
            if error.len != 0 || !body { return false; }
            fold_fact(tree, event.seq, event.kind, body, event.raw_len);
        }
        tree.next_event++;
    }
    return true;
}

fn compile_context(log: const effects::Journal&, history: const u8[:], window: i64,
                   out: u8[>..]&, sha: u8[>..]&, active: u8[>..]&) -> bool {
    var tree = Tree { .. };
    return compile_increment(log, tree, history, window, out, sha, active);
}

fn compile_increment(log: const effects::Journal&, tree: Tree&, history: const u8[:], window: i64,
                     out: u8[>..]&, sha: u8[>..]&, active: u8[>..]&) -> bool {
    if !refresh(log, tree) { return false; }
    active.clear();
    if tree.stack.len > 0 { active.append(active_id(tree)); }
    else { active.append("root"); }
    return compile_lifo(history, log.message_seqs, tree, window, out, sha);
}

// Reconstruct full ScopeTree from raw JSONL fact-log bytes.
fn fold_jsonl(raw: const u8[:], tree: Tree&, has_unresolved_unsafe: bool = false) -> bool {
    tree.has_unresolved_unsafe = has_unresolved_unsafe;
    var start = 0;
    for ch, i in raw {
        if ch != '\n' { continue; }
        if i <= start { start = i + 1; continue; }
        var nodes: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let entry, err = json::parse(raw[start..i], nodes, buf);
        if err.len != 0 || !entry { return false; }
        let kind = str(value::text(entry, "type"));
        let seq = value::number(entry, "seq", 0);
        let body = json::member(entry, "payload");
        if body { fold_fact(tree, seq, kind[..], body, i - start); }
        start = i + 1;
    }
    return true;
}

fn estimated_node_tokens(tree: const Tree&, idx: i64) -> i64 {
    if idx < 0 || idx >= tree.nodes.len { return 0; }
    let n = tree.nodes[idx];
    let est = (n.observed_bytes + 3) / 4;
    return if n.node_tokens > est { n.node_tokens } else { est };
}

fn pressure_tier(tree: const Tree&, window_tokens: i64) -> i64 {
    let idx = active_index(tree);
    if idx < 0 { return 0; }
    return policy::scope_pressure_tier(estimated_node_tokens(tree, idx), window_tokens);
}

fn lines_to_json_array(lines: const u8[:], out: u8[>..]&) {
    out.push('[');
    var first = true;
    var pos = 0;
    for ch, i in lines {
        if ch == '\n' {
            if i > pos {
                if !first { out.push(','); }
                first = false;
                json::format_string(out, lines[pos..i]);
            }
            pos = i + 1;
        }
    }
    if pos < lines.len {
        if !first { out.push(','); }
        json::format_string(out, lines[pos..]);
    }
    out.push(']');
}

fn lines_to_comma_list(lines: const u8[:], out: u8[>..]&) {
    if lines.len == 0 { out.append("none"); return; }
    var first = true;
    var pos = 0;
    for ch, i in lines {
        if ch == '\n' {
            if i > pos {
                if !first { out.append(", "); }
                first = false;
                out.append(lines[pos..i]);
            }
            pos = i + 1;
        }
    }
    if pos < lines.len {
        if !first { out.append(", "); }
        out.append(lines[pos..]);
    }
}

// Render deterministic 2-message folded pair (assistant + user) matching Rust `render_closed_scope_messages`.
fn render_closed_pair(tree: const Tree&, idx: i64, out: u8[>..]&) {
    let n = tree.nodes[idx];
    let summary = node_summary(tree, idx);
    let memory = node_memory(tree, idx);
    let assistant_text = str("[Scope ", n.id[..], " closed: ", summary, "]\n", memory);
    var paths_list: u8[>..] = [];
    lines_to_comma_list(node_paths(tree, idx), paths_list);
    var fails_list: u8[>..] = [];
    lines_to_comma_list(node_fails(tree, idx), fails_list);
    let dig = if n.digest.len == 0 { "none" } else { n.digest[..] };
    let kernel_text = str("[Kernel Facts for scope ", n.id[..], "] changed_paths=", paths_list[..],
        "; effect_digest=", dig, "; verified=", n.verified, "; failed_receipts=", fails_list[..]);
    if out.len > 0 { out.push(','); }
    format(out, "{\"role\":\"assistant\",\"content\":", value::quoted(assistant_text)[..], "},{\"role\":\"user\",\"content\":", value::quoted(kernel_text)[..], "}");
}

// Build read-only ScopeTreeSnapshot JSON for `_aster/session/scope_tree/update`.
fn snapshot_json(tree: const Tree&, window_tokens: i64) -> u8[>..] {
    var out = str("{\"schema\":\"", SNAPSHOT_SCHEMA, "\"");
    let active = active_index(tree);
    if active >= 0 {
        format(out, ",\"active_scope_id\":", value::quoted(tree.nodes[active].id[..])[..]);
    }
    format(out, ",\"active_depth\":", tree.stack.len, ",\"nodes\":[");
    for n, i in tree.nodes {
        if i > 0 { out.push(','); }
        let status = if n.status == STATUS_CLOSED { "closed" } else { "open" };
        format(out, "{\"scope_id\":", value::quoted(n.id[..])[..], ",\"parent_id\":", value::quoted(n.parent[..])[..],
            ",\"depth\":", n.depth, ",\"summary\":", value::quoted(node_summary(tree, i))[..], ",\"status\":\"", status, "\"");
        if n.status == STATUS_CLOSED {
            // Only the UI projection is a preview. Keep the full memory in the fold.
            let memory = node_memory(tree, i);
            var end = min(memory.len, 256);
            while end > 0 && end < memory.len && (memory[end] & 192) == 128 { end--; }
            format(out, ",\"memory\":", value::quoted(memory[..end])[..]);
        }
        if n.digest.len > 0 {
            format(out, ",\"effect_digest\":", value::quoted(n.digest[..])[..]);
        }
        let p = node_paths(tree, i);
        if p.len > 0 {
            out.append(",\"changed_paths\":");
            if n.status == STATUS_OPEN {
                var observed: u8[>..] = [];
                join_sorted_lines(p, observed);
                lines_to_json_array(observed, out);
            } else { lines_to_json_array(p, out); }
        }
        format(out, ",\"verified\":", n.verified, ",\"node_tokens\":", estimated_node_tokens(tree, i), "}");
    }
    out.push(']');
    if active >= 0 {
        let tokens = estimated_node_tokens(tree, active);
        let tier = policy::scope_pressure_tier(tokens, window_tokens);
        let pct = if window_tokens > 0 { (tokens * 100) / window_tokens } else { 0 };
        let tier_name = if tier == 2 { "high" } else if tier == 1 { "advisory" } else { "normal" };
        format(out, ",\"pressure\":{\"scope_id\":", value::quoted(tree.nodes[active].id[..])[..],
            ",\"node_tokens\":", tokens, ",\"window_tokens\":", window_tokens, ",\"percent\":", pct,
            ",\"tier\":\"", tier_name, "\"}");
    }
    out.push('}');
    return out;
}

// Build CompactBarrierV1 JSON when active scopes or unverified digests exist.
fn barrier_json(tree: const Tree&, cut_seq: i64) -> u8[>..] {
    if tree.stack.len == 0 && tree.unverified_digests.len == 0 { return str(""); }
    var out = str("{\"schema\":\"", BARRIER_SCHEMA, "\",\"active_stack\":[");
    for idx, i in tree.stack {
        if i > 0 { out.push(','); }
        let n = tree.nodes[idx];
        format(out, "{\"schema\":\"", OPEN_SCHEMA, "\",\"scope_id\":", value::quoted(n.id[..])[..],
            ",\"parent_id\":", value::quoted(n.parent[..])[..], ",\"depth\":", n.depth,
            ",\"summary\":", value::quoted(node_summary(tree, idx))[..], ",\"open_seq\":", n.open_seq, "}");
    }
    out.append("],\"unverified_digests\":");
    lines_to_json_array(tree.unverified_digests[..], out);
    format(out, ",\"cut_seq\":", cut_seq, "}");
    return out;
}

fn barrier_lineage_text(tree: const Tree&) -> u8[>..] {
    if tree.stack.len == 0 && tree.unverified_digests.len == 0 { return str(""); }
    var out = str("## Active Scope Lineage\n");
    for idx in tree.stack {
        let n = tree.nodes[idx];
        format(out, "- ", n.id[..], " (depth ", n.depth, ", parent ", n.parent[..], "): ", node_summary(tree, idx), "\n");
    }
    if tree.unverified_digests.len > 0 {
        var list: u8[>..] = [];
        lines_to_comma_list(tree.unverified_digests[..], list);
        format(out, "- Unverified effect digests: ", list[..], "\n");
    }
    return out;
}

// A batch is a single wire unit. A boundary that also carries business
// calls belongs outside the fold, including all its matching results.
fn mixed_boundary(message: json::Node?) -> bool {
    if value::text(message, "role") != "assistant" { return false; }
    let calls = json::member(message, "tool_calls");
    if !calls || !value::is_array(calls) { return false; }
    var count = 0;
    var scope = false;
    json::each(calls) { call =>
        count++;
        if is_scope_tool(value::text(json::member(call, "function"), "name")) { scope = true; }
    }
    return scope && count > 1;
}

// Compile comma-separated JSON message history with LIFO right-edge folding.
// When `tree.nodes.len == 0`, returns `history` untouched.
// Also writes `prefix_sha256` over the immutable left prefix.
fn compile_lifo(history: const u8[:], msg_seqs: const i64[:], tree: const Tree&, window_tokens: i64,
                out: u8[>..]&, prefix_sha256: u8[>..]&) -> bool {
    out.clear();
    prefix_sha256.clear();
    if tree.nodes.len == 0 {
        out.append(history);
        prefix_sha256.append("sha256:");
        crypto::sha256_hex(out[..], prefix_sha256);
        return true;
    }
    let raw = str("[", history, "]");
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let messages, err = json::parse(raw, nodes, strings);
    guard messages else { out.append(history); return false; }
    if err.len != 0 || !value::is_array(messages) { out.append(history); return false; }

    var msg_nodes: json::Node?[>..] = [];
    json::each(messages) { m => msg_nodes.push(m); }
    if msg_nodes.len != msg_seqs.len {
        out.append(history);
        prefix_sha256.append("sha256:");
        crypto::sha256_hex(out[..], prefix_sha256);
        return true;
    }

    // Collect top-most closed scopes sorted by open_seq.
    var top_closed: i64[>..] = [];
    for n, i in tree.nodes {
        if n.status != STATUS_CLOSED { continue; }
        let p_idx = find_node(tree, n.parent[..]);
        if p_idx >= 0 && tree.nodes[p_idx].status == STATUS_CLOSED { continue; }
        top_closed.push(i);
    }
    sort(top_closed[..]) { a, b => tree.nodes[a].open_seq < tree.nodes[b].open_seq }

    var cursor = 0;
    var active_edge = 0;
    var emitted_count = 0;
    var last_folded_close_seq = -1;
    for idx in top_closed {
        let n = tree.nodes[idx];
        if n.close_seq <= tree.last_barrier_cut { continue; }
        var start_idx = cursor;
        while start_idx < msg_seqs.len && msg_seqs[start_idx] < n.open_seq { start_idx++; }
        if start_idx == msg_seqs.len { continue; }
        var stop = start_idx;
        while stop < msg_seqs.len && msg_seqs[stop] <= n.close_seq { stop++; }
        if stop == start_idx { continue; }
        if value::text(msg_nodes[start_idx], "role") == "tool" {
            var owner = start_idx;
            while owner > cursor && value::text(msg_nodes[owner], "role") == "tool" { owner--; }
            if mixed_boundary(msg_nodes[owner]) {
                while start_idx < msg_nodes.len && value::text(msg_nodes[start_idx], "role") == "tool" { start_idx++; }
            } else if msg_seqs[owner] != 0 { start_idx = owner; }
        }
        if stop < msg_nodes.len && value::text(msg_nodes[stop], "role") == "tool" {
            var owner = stop;
            while owner > cursor && value::text(msg_nodes[owner], "role") == "tool" { owner--; }
            if mixed_boundary(msg_nodes[owner]) { stop = owner; }
            else {
                while stop < msg_nodes.len && value::text(msg_nodes[stop], "role") == "tool" { stop++; }
            }
        }
        stop = max(stop, start_idx);
        for k in cursor..start_idx {
            if out.len > 0 { out.push(','); }
            value::write(out, msg_nodes[k]);
            emitted_count++;
        }
        if !policy::scope_prefix_safe(active_edge, emitted_count) { return false; }
        render_closed_pair(tree, idx, out);
        emitted_count += 2;
        active_edge = emitted_count;
        last_folded_close_seq = n.close_seq;
        cursor = stop;
    }
    let active = active_index(tree);
    var prefix_byte_end = -1;
    if active >= 0 && last_folded_close_seq == tree.nodes[active].open_seq {
        prefix_byte_end = out.len;
        let an = tree.nodes[active];
        let opened_msg = str("[Active scope ", an.id[..], " opened (parent=", an.parent[..], ", depth=", an.depth, "): ", node_summary(tree, active), "]");
        let cont_msg = str("Continue working inside active scope ", an.id[..], ".");
        if out.len > 0 { out.push(','); }
        format(out, "{\"role\":\"assistant\",\"content\":", value::quoted(opened_msg[..])[..], "},{\"role\":\"user\",\"content\":", value::quoted(cont_msg[..])[..], "}");
    }
    for k in cursor..msg_nodes.len {
        if active >= 0 && prefix_byte_end < 0 && msg_seqs[k] >= tree.nodes[active].open_seq {
            prefix_byte_end = out.len;
        }
        if out.len > 0 { out.push(','); }
        value::write(out, msg_nodes[k]);
    }
    if prefix_byte_end < 0 { prefix_byte_end = out.len; }
    prefix_sha256.append("sha256:");
    crypto::sha256_hex(out[..prefix_byte_end], prefix_sha256);

    // Apply one-shot pressure advisory ONLY to the tail tool message if tier >= 1.
    let tier = pressure_tier(tree, window_tokens);
    if tier >= 1 && active >= 0 {
        let tokens = estimated_node_tokens(tree, active);
        let pct = if window_tokens > 0 { (tokens * 100) / window_tokens } else { 0 };
        let hint = if tier == 2 {
            str("\n[scope pressure: high] Active scope ", tree.nodes[active].id[..], " uses ~", tokens, " tokens (~", pct,
                "% of window). Fold this scope soon with scope_close / scope_next or offload bulk exploration via program/task.")
        } else {
            str("\n[scope pressure: advisory] Active scope ", tree.nodes[active].id[..], " uses ~", tokens, " tokens (~", pct,
                "% of window). Consider closing with scope_close or advancing with scope_next once this subtask settles.")
        };
        append_pressure_to_tail_tool(out, hint[..]);
    }
    return true;
}

fn append_pressure_to_tail_tool(history: u8[>..]&, hint: const u8[:]) {
    let raw = str("[", history[..], "]");
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let messages, err = json::parse(raw, nodes, strings);
    guard messages else { return; }
    if err.len != 0 || !value::is_array(messages) { return; }
    var items: json::Node?[>..] = [];
    json::each(messages) { m => items.push(m); }
    if items.len == 0 { return; }
    let last = items[items.len - 1];
    if value::text(last, "role") != "tool" { return; }
    let body = value::text(last, "content");
    if find(body, "[scope pressure:") >= 0 { return; }
    let call_id = str(value::text(last, "tool_call_id"));
    let updated = str(body, hint);
    var rebuilt: u8[>..] = [];
    for i in items.len - 1 {
        if i > 0 { rebuilt.push(','); }
        value::write(rebuilt, items[i]);
    }
    if items.len > 1 { rebuilt.push(','); }
    format(rebuilt, "{\"role\":\"tool\",\"tool_call_id\":", value::quoted(call_id[..])[..], ",\"content\":", value::quoted(updated[..])[..], "}");
    history.clear();
    history.append(rebuilt[..]);
}

fn close_body(tree: const Tree&, idx: i64, memory: const u8[:], checked: bool,
              dig: u8[>..]&, verified: bool&) -> u8[>..] {
    let n = tree.nodes[idx];
    if n.invalid_evidence { return str(""); }
    var paths: u8[>..] = [];
    var fails: u8[>..] = [];
    join_sorted_lines(node_paths(tree, idx), paths);
    join_sorted_lines(node_fails(tree, idx), fails);
    dig.append(canonical_digest(n.id[..], paths, fails)[..]);
    verified = !tree.has_unresolved_unsafe && !n.incomplete && fails.len == 0 && (paths.len == 0 || checked);
    var body = str("{\"schema\":\"", CLOSE_SCHEMA, "\",\"scope_id\":", value::quoted(n.id[..])[..],
        ",\"memory\":", value::quoted(memory)[..], ",\"effect_digest\":", value::quoted(dig[..])[..], ",\"changed_paths\":");
    lines_to_json_array(paths, body);
    body.append(",\"failed_receipts\":");
    lines_to_json_array(fails, body);
    format(body, ",\"verified\":", verified, ",\"node_tokens\":", estimated_node_tokens(tree, idx), "}");
    return body;
}

// Execute `scope_open`, `scope_close`, or `scope_next` tool against the durable journal.
fn execute_tool(run: const agent::Run&, log: effects::Journal&, name: const u8[:], args: json::Node?, call_id: const u8[:], out: u8[>..]&) -> bool {
    var tree = Tree { .. };
    if !refresh(log, tree) { out.append(effects::INVALID); return false; }
    let has_unsafe = tree.has_unresolved_unsafe;
    let depth = tree.stack.len;

    if name == "scope_open" {
        let summary = trim(value::text(args, "summary"));
        if summary.len == 0 || summary.len > 512 {
            out.append("summary must be a non-empty string (1..512 bytes)");
            return false;
        }
        if run.mode == 1 {
            out.append("scope_open is unavailable in read-only Plan mode");
            return false;
        }
        if !policy::scope_transition_allowed(run.mode, depth, 0, has_unsafe) {
            out.append("scope_open rejected: maximum scope nesting depth (8) reached");
            return false;
        }
        let sid = next_scope_id(tree);
        let parent = if depth == 0 { "root" } else { active_id(tree) };
        let new_depth = depth + 1;
        let open_seq = log.seq + 1;
        let body = str("{\"schema\":\"", OPEN_SCHEMA, "\",\"scope_id\":", value::quoted(sid[..])[..],
            ",\"parent_id\":", value::quoted(parent)[..], ",\"depth\":", new_depth,
            ",\"summary\":", value::quoted(summary)[..], ",\"open_seq\":", open_seq, "}");
        if !effects::append(log, OPEN_KIND, str("scope-open:", sid[..]), call_id, body[..]) {
            out.append(effects::UNAVAILABLE);
            return false;
        }
        if !refresh(log, tree) { out.append(effects::UNAVAILABLE); return false; }
        let snap = snapshot_json(tree, if run.model.context > 0 { run.model.context } else { 128000 });
        agent::post(agent::Event { kind: agent::SCOPE_TREE_UPDATED, owner: run.owner, data: snap[..], .. });
        format(out, "Scope ", sid[..], " opened (parent=", parent, ", depth=", new_depth, "): ", summary);
        return true;
    }

    if name == "scope_close" {
        let memory = trim(value::text(args, "memory"));
        if memory.len == 0 || memory.len > 4096 {
            out.append("memory must be a non-empty string (1..4096 bytes)");
            return false;
        }
        if run.mode == 1 {
            out.append("scope_close is unavailable in read-only Plan mode");
            return false;
        }
        if depth == 0 {
            out.append("scope_close rejected: no active subtask scope to close");
            return false;
        }
        if has_unsafe {
            out.append("scope_close refused: active scope has unresolved non-replayable tool obligations; reconcile or verify them before folding this scope");
            return false;
        }
        if !policy::scope_transition_allowed(run.mode, depth, 1, has_unsafe) {
            out.append("scope_close refused by active scope policy");
            return false;
        }
        let idx = active_index(tree);
        let sid = str(tree.nodes[idx].id[..]);
        var dig: u8[>..] = [];
        var verified = false;
        let body = close_body(tree, idx, memory, log.verified, dig, verified);
        if body.len == 0 { out.append("Cannot fold malformed scope evidence."); return false; }
        if !effects::append(log, CLOSE_KIND, str("scope-close:", sid[..]), call_id, body[..]) {
            out.append(effects::UNAVAILABLE);
            return false;
        }
        if !refresh(log, tree) { out.append(effects::UNAVAILABLE); return false; }
        let snap = snapshot_json(tree, if run.model.context > 0 { run.model.context } else { 128000 });
        agent::post(agent::Event { kind: agent::SCOPE_TREE_UPDATED, owner: run.owner, data: snap[..], .. });
        format(out, "Scope ", sid[..], " closed and folded (effect_digest=", if dig.len == 0 { "none" } else { dig[..] }, ", verified=", verified, ")");
        return true;
    }

    if name == "scope_next" {
        let memory = trim(value::text(args, "memory"));
        let summary = trim(value::text(args, "summary"));
        if memory.len == 0 || memory.len > 4096 || summary.len == 0 || summary.len > 512 {
            out.append("memory and summary must be non-empty strings");
            return false;
        }
        if run.mode == 1 {
            out.append("scope_next is unavailable in read-only Plan mode");
            return false;
        }
        if depth == 0 {
            out.append("scope_next rejected: no active subtask scope to advance");
            return false;
        }
        if has_unsafe {
            out.append("scope_next refused: active scope has unresolved non-replayable tool obligations; reconcile or verify them before advancing");
            return false;
        }
        if !policy::scope_transition_allowed(run.mode, depth, 2, has_unsafe) {
            out.append("scope_next refused by active scope policy");
            return false;
        }
        let idx = active_index(tree);
        let old_id = str(tree.nodes[idx].id[..]);
        let parent = str(tree.nodes[idx].parent[..]);
        let cur_depth = tree.nodes[idx].depth;
        let new_id = next_scope_id(tree);
        var dig: u8[>..] = [];
        var verified = false;
        let closed_body = close_body(tree, idx, memory, log.verified, dig, verified);
        if closed_body.len == 0 { out.append("Cannot fold malformed scope evidence."); return false; }
        let open_seq = log.seq + 1;
        let opened_body = str("{\"schema\":\"", OPEN_SCHEMA, "\",\"scope_id\":", value::quoted(new_id[..])[..],
            ",\"parent_id\":", value::quoted(parent[..])[..], ",\"depth\":", cur_depth,
            ",\"summary\":", value::quoted(summary)[..], ",\"open_seq\":", open_seq, "}");
        let body = str("{\"schema\":\"", NEXT_SCHEMA, "\",\"closed\":", closed_body[..], ",\"opened\":", opened_body[..], "}");
        if !effects::append(log, NEXT_KIND, str("scope-next:", old_id[..], "->", new_id[..]), call_id, body[..]) {
            out.append(effects::UNAVAILABLE);
            return false;
        }
        if !refresh(log, tree) { out.append(effects::UNAVAILABLE); return false; }
        let snap = snapshot_json(tree, if run.model.context > 0 { run.model.context } else { 128000 });
        agent::post(agent::Event { kind: agent::SCOPE_TREE_UPDATED, owner: run.owner, data: snap[..], .. });
        format(out, "Scope ", old_id[..], " closed and advanced to sibling ", new_id[..], " (parent=", parent[..], ", depth=", cur_depth, "): ", summary);
        return true;
    }

    out.append("Unknown scope tool");
    return false;
}
