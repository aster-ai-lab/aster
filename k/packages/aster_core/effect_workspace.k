// Bounded, content-aware filesystem observations. Never follow symbolic
// links or include Aster's own session data in a tool's change set.
namespace effects;
import std;
import os;
import channel;
import sync;
import aster_os;
import crypto;
import hex;
import text.unicode;
import .config;
import .value;
import .effect_log;

struct Stamp {
    path_at: i64 = 0,
    path_len: i64 = 0,
    key: u8[32] = [0; 32],
    content: u8[32] = [0; 32],
    kind: i32 = 0,
    mode: i32 = 0,
    size: i64 = 0,
    version: u64[6] = [0; 6],
    versioned: bool = false,
    deferred: bool = false,
}

root struct Snapshot {
    entry_limit: i64 = config::DEFAULT_OBSERVATION_ENTRIES,
    limit_reason: u8[..96] = "",
    root: u8[..4096] = "",
    cancel: sync::CancelToken = sync::CancelToken { .. },
    paths: u8[>..] = [],
    items: Stamp[>..] = [],
    bytes: i64 = 0,
    partial: bool = false,
}

fn stamp_name(snapshot: const Snapshot&, item: const Stamp&) -> const u8[:] {
    return snapshot.paths[item.path_at..item.path_at + item.path_len];
}

fn stopped(token: sync::CancelToken) -> bool {
    return sync::cancel_token_valid(token) && sync::cancel_token_is_canceled(token);
}

fn exceeded(snapshot: Snapshot&, kind: const u8[:], limit: i64) {
    snapshot.partial = true;
    if snapshot.limit_reason.len == 0 { format(snapshot.limit_reason, "workspace ", kind, " limit exceeded (", limit, ")"); }
}

fn path_budget(snapshot: const Snapshot&) -> i64 {
    return 8388608 * snapshot.entry_limit / config::DEFAULT_OBSERVATION_ENTRIES;
}

fn scan(snapshot: Snapshot&, root: const u8[:], relative: const u8[:]) {
    if stopped(snapshot.cancel) { snapshot.partial = true; return; }
    let dir = config::join_path(root, relative);
    var list: dirscan::Entry[>..] = [];
    if stat_kind(dir, false) != 2 || !dirscan::read(dir, list) { snapshot.partial = true; return; }
    sort(list[..]) { a, b => compare(a.name, b.name) < 0 }
    for entry in list {
        if stopped(snapshot.cancel) { snapshot.partial = true; return; }
        if entry.name[..] == ".git" || entry.name[..] == ".aster" { continue; }
        if snapshot.items.len >= snapshot.entry_limit { exceeded(snapshot, "entry", snapshot.entry_limit); return; }
        let name = if relative.len > 0 { str(relative, "/", entry.name[..]) } else { str(entry.name[..]) };
        if name.len > 3800 { exceeded(snapshot, "single path bytes", 3800); continue; }
        if snapshot.paths.len + name.len > path_budget(snapshot) { exceeded(snapshot, "path bytes", path_budget(snapshot)); return; }
        if !unicode::valid_utf8(name) { snapshot.partial = true; continue; }
        let path = config::join_path(root, name);
        let info, ok = os::lstat(path);
        if !ok || info.kind != entry.kind { snapshot.partial = true; continue; }
        if info.kind == 2 {
            if relative.len == 0 && (entry.name[..] == ".Spotlight-V100" || entry.name[..] == ".fseventsd") {
                var probe: dirscan::Entry[>..] = [];
                if !dirscan::read(path, probe) { continue; }
            }
            if stat_kind(config::join_path(path,"CACHEDIR.TAG"),false) == 1 { continue; }
            if entry.name[..] == "target" && (stat_kind(config::join_path(dir,"Cargo.toml"),false) == 1 ||
                stat_kind(config::join_path(path,".rustc_info.json"),false) == 1) { continue; }
            if (entry.name[..] == ".venv" || entry.name[..] == "venv") && stat_kind(config::join_path(path,"pyvenv.cfg"),false) == 1 { continue; }
            if entry.name[..] == ".pytest_cache" || entry.name[..] == ".mypy_cache" || entry.name[..] == ".ruff_cache" ||
                entry.name[..] == "__pycache__" || entry.name[..] == ".next" || entry.name[..] == ".gradle" { continue; }
        }
        let file_type: i32 = if info.kind == 1 { 32768 } else if info.kind == 2 { 16384 } else { 40960 };
        var item = Stamp { path_at: snapshot.paths.len, path_len: name.len, key: crypto::sha256(name), kind: info.kind, mode: info.mode | file_type, .. };
        if info.kind == 1 {
            if info.size < 0 { snapshot.partial = true; continue; }
            item.size = info.size;
            item.versioned = filelock::node_stamp(path, info.size, info.mtime, item.version);
            snapshot.bytes = min(134217729, snapshot.bytes + min(134217729, info.size));
        } else if info.kind == 3 {
            var data: u8[>..] = [];
            if !readlink(path, data) { snapshot.partial = true; continue; }
            item.content = crypto::sha256(data);
        } else if info.kind != 2 { snapshot.partial = true; continue; }
        snapshot.items.push(item);
        snapshot.paths.append(name[..]);
    }
}

// Splitting the sorted traversal into independent batches bounds I/O
// concurrency when a full set of content digests is required.
struct Range {
    root: u8[],
    names: u8[],
    items: Stamp[],
    start: i64,
    channel: channel::ByteChannel,
    cancel: sync::CancelToken,
}

fn fingerprint(root: const u8[:], name: const u8[:], item: Stamp&, cancel: sync::CancelToken) -> bool {
    // Only deferred changes have already been charged to the delta byte budget.
    if !item.deferred && item.size > 33554432 { return false; }
    let file = config::join_path(root, name);
    let info, exists = os::lstat(file);
    if !exists || info.kind != 1 || info.size != item.size || item.size < 0 { return false; }
    let fd = os_reader::open(file);
    if fd == 0 { return false; }
    defer os_reader::close(fd);
    var data: u8[>..] = [];
    var hash = crypto::sha256_init();
    var remaining = item.size;
    loop {
        if stopped(cancel) { return false; }
        data.clear();
        let n = os_reader::read(fd, data, min(65536, remaining + 1));
        if n < 0 || n > remaining { return false; }
        if n == 0 { break; }
        crypto::sha256_update(hash, data);
        remaining -= n;
    }
    if remaining != 0 { return false; }
    if item.versioned {
        let current, ok = os::lstat(file);
        var stamp: u64[6] = [0; 6];
        if !ok || current.kind != 1 || current.size != item.size ||
           !filelock::node_stamp(file, current.size, current.mtime, stamp) || stamp[..] != item.version[..] { return false; }
    }
    item.content = crypto::sha256_final(hash);
    return true;
}

thread_fn hash_range(batch: Range) {
    var result: u8[>..] = [];
    for i in 4 { result.push(((batch.start >> (8 * i)) & 255) as u8); }
    for entry in batch.items {
        if stopped(batch.cancel) { break; }
        if entry.kind == 1 {
            var item = entry;
            let name = batch.names[item.path_at..item.path_at + item.path_len];
            result.push(if fingerprint(batch.root, name, item, batch.cancel) { 1 } else { 0 });
            result.append(item.content[..]);
        }
    }
    channel::try_send(batch.channel, result);
}

fn fill(snapshot: Snapshot&, root: const u8[:], start: i64, end: i64, allow_defer: bool = false) {
    for i in start..end {
        if stopped(snapshot.cancel) { snapshot.partial = true; return; }
        var item = snapshot.items[i];
        if item.kind == 1 {
            if !fingerprint(root, stamp_name(snapshot, item), item, snapshot.cancel) {
                if allow_defer && item.versioned && !stopped(snapshot.cancel) { item.deferred = true; }
                else { snapshot.partial = true; }
            }
            snapshot.items[i] = item;
        }
    }
}

fn hashes(snapshot: Snapshot&, root: const u8[:], allow_defer: bool = false) {
    let count = snapshot.items.len;
    let threads = min(min(6, hardware_threads()), count / 512);
    if threads < 2 { fill(snapshot, root, 0, count, allow_defer); return; }
    let stride = (count + threads - 1) / threads;
    let channel = channel::open_bytes(threads, 33 * stride + 4);
    defer { channel::close(channel); channel::release(channel); }
    var workers: i64[>..] = [];
    for page in 1..threads {
        let start = page * stride;
        let end = min(count, start + stride);
        let base = snapshot.items[start].path_at;
        let last = snapshot.items[end - 1];
        var stamps: Stamp[>..] = [];
        for i in start..end {
            var item = snapshot.items[i];
            item.path_at -= base;
            stamps.push(item);
        }
        let batch = Range { root: root, names: snapshot.paths[base..last.path_at + last.path_len], items: stamps[..], start: start, channel: channel, cancel: snapshot.cancel };
        workers.push(thread_spawn_contained(hash_range, copy(batch)));
    }
    fill(snapshot, root, 0, stride);
    for worker in workers { if !thread_wait(worker) { snapshot.partial = true; } }
    for _ in workers.len {
        var chunk: u8[>..] = [];
        if channel::try_recv(channel, chunk) != 1 || chunk.len < 4 { snapshot.partial = true; break; }
        var start = 0;
        for i in 4 { start += (chunk[i] as i64) << (8 * i); }
        if start < stride || start >= count || start % stride != 0 { snapshot.partial = true; break; }
        var at = 4;
        for i in start..min(count, start + stride) {
            if snapshot.items[i].kind == 1 {
                if at + 33 > chunk.len { snapshot.partial = true; break; }
                if chunk[at] == 0 { snapshot.partial = true; }
                for j in 32 { snapshot.items[i].content[j] = chunk[at + j + 1]; }
                at += 33;
            }
        }
        if at != chunk.len { snapshot.partial = true; }
    }
}

fn capture(snapshot: Snapshot&, root: const u8[:], cancel: sync::CancelToken = sync::CancelToken { .. }, require_content: bool = false) {
    if root.len > 4096 { snapshot.partial = true; return; }
    snapshot.root.append(root);
    snapshot.cancel = cancel;
    scan(snapshot, root, "");
    var pos = 0;
    while pos < snapshot.items.len && snapshot.limit_reason.len == 0 {
        let item = snapshot.items[pos];
        if item.kind == 2 {
            let dir = str(stamp_name(snapshot, item));
            scan(snapshot, root, dir);
        }
        pos++;
    }
    if pos < snapshot.items.len { snapshot.partial = true; }
    // As in Reconcile's non-Git walk, a large tree uses device, inode,
    // permissions, size and both nanosecond timestamps. Only affected
    // paths need full content hashes for the effect receipt.
    finish_capture(snapshot, !require_content && (snapshot.items.len > 64 || snapshot.bytes > 1048576), !require_content);
}

fn finish_capture(snapshot: Snapshot&, defer_content: bool, allow_defer: bool = false) {
    let root = str(snapshot.root[..]);
    if defer_content {
        var remaining = 134217728;
        for item, i in snapshot.items {
            if stopped(snapshot.cancel) { snapshot.partial = true; break; }
            if item.kind != 1 { continue; }
            if item.versioned { snapshot.items[i].deferred = true; }
            else if item.size > remaining { exceeded(snapshot, "content bytes", 134217728); }
            else {
                remaining -= item.size;
                fill(snapshot, root, i, i + 1);
            }
        }
    } else if snapshot.bytes > 134217728 { exceeded(snapshot, "content bytes", 134217728); }
    else {
        for item in snapshot.items {
            if item.kind == 1 && item.size > 33554432 { exceeded(snapshot, "file bytes", 33554432); break; }
        }
        hashes(snapshot, root, allow_defer);
    }
    sort(snapshot.items[..]) { a, b => compare(a.key[..], b.key[..]) < 0 }
}

fn identity(item: const Stamp&) -> u8[>..] {
    if item.kind == 0 { return str("""{"kind":"missing"}"""); }
    if item.kind == 2 { return str("{\"kind\":\"directory\",\"mode\":", item.mode, "}"); }
    if item.deferred {
        var state = str("{\"kind\":\"file\",\"mode\":", item.mode, ",\"size\":", item.size, ",\"stat\":[");
        for n, i in item.version { if i > 0 { state.push(','); } format(state, n); }
        state.append("]}");
        return state;
    }
    var hash = str("sha256:");
    hex::encode(hash, item.content[..]);
    let kind = if item.kind == 3 { "symlink" } else { "file" };
    return str("{\"kind\":\"", kind, "\",\"content_digest\":\"", hash[..], "\",\"mode\":", item.mode, "}");
}

fn workspace_digest(snapshot: const Snapshot&) -> u8[>..] {
    var st = crypto::sha256_init();
    crypto::sha256_update(st, "aster.code.effect-reconciled.workspace.v1\0");
    crypto::sha256_update(st, str("{\"partial\":", snapshot.partial, ",\"paths\":["));
    for item, i in snapshot.items {
        if i > 0 { crypto::sha256_update(st, ","); }
        crypto::sha256_update(st, str("[", value::quoted(stamp_name(snapshot, item))[..], ",", identity(item)[..], "]"));
    }
    crypto::sha256_update(st, "]}");
    return str("sha256:", cut(st)[..]);
}

fn delta(before: const Snapshot&, after: const Snapshot&, changed: bool&) -> u8[>..] {
    var i = 0;
    var j = 0;
    var count = 0;
    var remaining = 1073741824;
    var partial = before.partial || after.partial;
    var reason: u8[..96] = "";
    reason.append(if before.limit_reason.len > 0 { before.limit_reason[..] } else { after.limit_reason[..] });
    var out = str("{\"changes\":[");
    while i < before.items.len || j < after.items.len {
        let compare_keys = if i >= before.items.len { 1 } else if j >= after.items.len { -1 }
            else { compare(before.items[i].key[..], after.items[j].key[..]) };
        var left = Stamp { .. };
        var right = Stamp { .. };
        if compare_keys <= 0 { left = before.items[i]; i++; }
        if compare_keys >= 0 { right = after.items[j]; j++; }
        // A stopped directory walk cannot establish a deletion or creation.
        // Keep the receipt incomplete without inventing a missing file.
        if (left.kind == 0 && before.partial) || (right.kind == 0 && after.partial) { continue; }
        if left.kind == right.kind && left.mode == right.mode && left.size == right.size {
            if left.deferred || right.deferred {
                if left.versioned && right.versioned && left.version[..] == right.version[..] { continue; }
            } else if left.content[..] == right.content[..] { continue; }
        }
        changed = true;
        let path = if left.kind == 0 { stamp_name(after, right) } else { stamp_name(before, left) };
        if right.deferred {
            if right.size > remaining {
                if reason.len == 0 { reason.append("workspace changed content bytes limit exceeded (1073741824)"); }
                partial = true;
                continue;
            }
            remaining -= right.size;
            if stopped(after.cancel) || !fingerprint(after.root, path, right, after.cancel) {
                partial = true;
                continue;
            }
            right.deferred = false;
        }
        let previous = if left.deferred { str("null") } else { identity(left) };
        if count > 0 { out.push(','); }
        format(out, "{\"path\":", value::quoted(path)[..], ",\"before\":", previous[..], ",\"after\":", identity(right)[..], "}");
        count++;
        if count > 4096 || out.len > 900000 {
            return str("""{"changes":[],"completeness":"incomplete","reason":"change evidence exceeds budget","budget_exceeded":true}""");
        }
    }
    if partial {
        changed = true;
        if reason.len == 0 { reason.append("workspace observation is partial"); }
        format(out, "],\"completeness\":\"incomplete\",\"reason\":", value::quoted(reason)[..], "}");
    } else { out.append("],\"completeness\":\"complete\"}"); }
    return out;
}
