namespace sdk;
import std;
import time;
import json;
import sync;
import channel;
import aster_os;
import aster_vec;
import aster_core;
import .sdk;

struct MemoryStats {
    long_term_count: i64 = 0,
    recallable: i64 = 0,
    generation: i64 = 0,
    revision: i64 = 0,
}

// The workspace and store are resolved at host creation. Per-call arguments
// cannot redirect a memory write to a different workspace.
fn memory(app: const Agent&, id: i64) -> bool {
    return valid(app, id) && app.memory_dir.len > 0;
}

fn remember(app: const Agent&, id: i64, content: const u8[:], status: const u8[:] = "active",
            kind: const u8[:] = "semantic", tags: const u8[:] = "[]", importance: f64 = 0.5) -> bool {
    if !memory(app, id) || !memory::kind_valid(kind) || trim(content).len == 0 || content.len > 65536 ||
       contains(content, 0) || tags.len > 4096 || !(importance >= 0 && importance <= 1) ||
       (status != "active" && status != "superseded" && status != "tombstoned") { return false; }
    var table: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let labels, issue = json::parse(tags, table, bytes);
    if issue.len != 0 || !memory::strings_valid(labels, false) { return false; }
    var stamp: u8[>..] = [];
    if !time::format_rfc3339(time::now_unix(), stamp) { return false; }
    let records = str("[{\"id\":\"", store::unique()[..], "\",\"content\":", value::quoted(content)[..],
        ",\"timestamp\":", value::quoted(stamp)[..], ",\"memory_type\":", value::quoted(kind)[..],
        ",\"importance\":", importance, ",\"access_count\":0,\"last_accessed\":null,\"tags\":", value::encode(labels)[..],
        ",\"metadata\":{\"aster.memory.status\":", value::quoted(status)[..], ",\"session_id\":",
        value::quoted(app.sessions[id].session)[..], ",\"workspace\":", value::quoted(app.workspace)[..], "}}]");
    let token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    let gate = sync::atomic_i64_new();
    defer sync::atomic_i64_free(gate);
    return sync::cancel_token_valid(token) && gate.h != 0 && retention::commit(app.memory_dir, records, token, gate);
}

fn read_memory(app: const Agent&, id: i64, collection: avec::Collection&, stats: MemoryStats&) -> bool {
    if !memory(app, id) { return false; }
    let root = config::join_path(app.memory_dir, "durable_memory");
    let lock = memory::acquire(app.memory_dir, root);
    if lock == 0 { return false; }
    defer filelock::release(lock);
    if !memory::read_collection(root, collection) { return false; }
    stats = MemoryStats { generation: collection.generation, revision: collection.revision, .. };
    // Only adjust the private read snapshot. Historical records survive.
    for i in collection.docs.len {
        let record = collection.docs[i];
        if record.active {
            stats.long_term_count++;
            let allowed = memory::recallable(collection, record);
            collection.docs[i].active = allowed;
            if allowed { stats.recallable++; }
        }
    }
    return true;
}

fn memory_stats(app: const Agent&, id: i64, stats: MemoryStats&) -> bool {
    var collection = avec::Collection { .. };
    return read_memory(app, id, collection, stats);
}

fn recall(app: const Agent&, id: i64, query: const u8[:], limit: i64, out: u8[>..]&) -> bool {
    if limit < 1 || limit > 12 || trim(query).len == 0 || query.len > 8192 || contains(query, 0) { return false; }
    var collection = avec::Collection { .. };
    var stats = MemoryStats { .. };
    if !read_memory(app, id, collection, stats) { return false; }
    var view = memory::View { .. };
    var selected: i64[>..] = [];
    let terms = memory::folded(query, true);
    if !memory::collect_ranks(view, collection, terms, limit, selected) { return false; }
    let root = config::join_path(app.memory_dir, "durable_memory");
    var result = str("[");
    for index in selected {
        let item = collection.docs[index];
        if !item.active { return false; }
        let row = memory::inspect(root, collection, item);
        if row.len == 0 { return false; }
        if result.len > 1 { result.push(','); }
        result.append(row[..]);
    }
    result.push(']');
    out.append(result[..]);
    return true;
}

// Fetch only an artifact of this session's verified snapshot. A URI does
// not grant access to the same path in any other open session.
fn get_artifact(app: const Agent&, id: i64, uri: const u8[:], out: u8[>..]&) -> bool {
    if !valid(app, id) || app.sessions[id].active || artifacts::target(uri) != 3 { return false; }
    let s = app.sessions[id];
    let slot = channel::open_bytes(1, store::MAX_HISTORY);
    if slot.id == 0 { return false; }
    defer channel::release(slot);
    var bytes: u8[>..] = [];
    var bag = artifacts::Bag { .. };
    if !snapshot::verify(app.sessions_dir, app.workspace, s.directory, s.session, slot, s.package_context.binding) ||
       channel::try_recv(slot, bytes) != 1 || !artifacts::load(bytes, bag) { return false; }
    for entry in bag.entries {
        if !entry.evicted && entry.path[..] == uri {
            out.append(artifacts::data(bag, entry));
            return true;
        }
    }
    return false;
}
