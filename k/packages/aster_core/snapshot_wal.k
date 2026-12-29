// Shared FileSessionStore write-ahead log. A reader can recover a committed
// replacement after a crash between rename and the second append.
namespace swalog;
import std;
import os;
import json;
import aster_os;
import .store;
import .value;
import .effect_log;

const SCHEMA = "aster.code.session-store-wal-entry.v1";
const LEGACY = "a3s.code.session-store-wal-entry.v1";
const DOMAIN = "aster.code.session-store-wal-entry.identity.v1";
const LEGACY_DOMAIN = "a3s.code.session-store-wal-entry.identity.v1";
const SNAPSHOT = "aster.code.session-store-snapshot.identity.v1";
const WAL = "v1/wal/session-store.ndjson";

struct Entry {
    sequence: i64,
    stamp: i64,
    session: u8[..128] = "",
    digest: u8[..71] = "",
    committed: bool = false,
}

fn checksum(schema: const u8[:], seq: i64, id: const u8[:], digest: const u8[:], phase: const u8[:], ms: i64) -> u8[>..] {
    let data = str("{\"schema\":\"", schema, "\",\"sequence\":", seq, ",\"session_id\":", value::quoted(id)[..],
        ",\"snapshot_digest\":\"", digest, "\",\"phase\":\"", phase, "\",\"recorded_at_ms\":", ms, "}");
    return effects::digest(if schema == SCHEMA { DOMAIN } else { LEGACY_DOMAIN }, data);
}

fn line(seq: i64, id: const u8[:], digest: const u8[:], phase: const u8[:], ms: i64) -> u8[>..] {
    let hash = checksum(SCHEMA, seq, id, digest, phase, ms);
    return str("{\"schema\":\"", SCHEMA, "\",\"sequence\":", seq, ",\"sessionId\":", value::quoted(id)[..],
        ",\"snapshotDigest\":\"", digest, "\",\"phase\":\"", phase, "\",\"recordedAtMs\":", ms, ",\"entryDigest\":\"", hash[..], "\"}\n");
}

fn decode(row: const u8[:], entries: Entry[>..]&) -> bool {
    if row.len == 0 || row.len > 4096 { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let record, problem = json::parse(row, nodes, strings);
    let schema = value::text(record, "schema");
    let id = value::text(record, "sessionId");
    let digest = value::text(record, "snapshotDigest");
    let phase = value::text(record, "phase");
    let seq = value::number(record, "sequence");
    let stamp = value::number(record, "recordedAtMs", -1);
    if problem.len != 0 || !value::fields(record, " schema sequence sessionId snapshotDigest phase recordedAtMs entryDigest ") ||
        (schema != SCHEMA && schema != LEGACY) || id.len == 0 || id.len > 128 || contains(id, 0) ||
        seq <= 0 || seq >= 9223372036854775806 || stamp < 0 || stamp >= 9223372036854775806 ||
        (phase != "intent" && phase != "committed") || !effects::valid_digest(digest) ||
        value::text(record, "entryDigest") != checksum(schema, seq, id, digest, phase, stamp)[..] { return false; }
    var item = Entry { sequence: seq, stamp: stamp, committed: phase == "committed", .. };
    item.session.append(id);
    item.digest.append(digest);
    entries.push(item);
    return true;
}

// Out-of-order commit records can be emitted while sealing earlier open
// intents. Compare exact identities, not just sequence numbers.
fn scan(raw: const u8[:], id: const u8[:], installed: const u8[:], repairs: u8[>..]&) -> i64 {
    var entries: Entry[>..] = [];
    var pos = 0;
    for byte, i in raw {
        if byte != '\n' { continue; }
        let row = trim(raw[pos..i]);
        if row.len > 0 && !decode(row, entries) { return -1; }
        pos = i + 1;
    }
    if pos != raw.len { return -1; }
    sort(entries[..]) { a,b => a.sequence < b.sequence }
    var next = 1;
    var i = 0;
    while i < entries.len {
        let item = entries[i];
        if item.sequence < next { return -1; }
        next = item.sequence + 1;
        i++;
        if i < entries.len && entries[i].sequence == item.sequence {
            if entries[i].committed == item.committed || item.session[..] != entries[i].session[..] ||
                item.digest[..] != entries[i].digest[..] { return -1; }
            i++;
        } else if !item.committed && item.session[..] == id && item.digest[..] == installed {
            repairs.append(line(item.sequence, id, installed, "committed", item.stamp + 1)[..]);
        }
    }
    return next;
}

fn acquire(root: const u8[:]) -> u64 {
    if !store::private_dir(root) || !store::private_dir(config::join_path(root, "v1")) ||
       !store::private_dir(config::join_path(root, "v1/sessions")) { return 0; }
    let dir = config::join_path(root, "v1/wal");
    if !store::private_dir(dir) { return 0; }
    let lock = config::join_path(dir, "session-store.lock");
    if stat_kind(lock, false) == 0 && (!append_file(lock, "") || !chmod(lock, 384)) { return 0; }
    for i in 250 {
        let handle = filelock::acquire(lock, true);
        if handle != 0 { return handle; }
        if stat_kind(lock, false) != 1 { return 0; }
        sleep_ms(2);
    }
    return 0;
}

fn commit(root: const u8[:], id: const u8[:], prior: const u8[:], snapshot: const u8[:]) -> bool {
    if !store::valid_id(id) || snapshot.len == 0 || snapshot.len > store::MAX_HISTORY { return false; }
    let handle = acquire(root);
    if handle == 0 { return false; }
    defer filelock::release(handle);
    if stat_kind(config::join_path(root, "v1/writer_lease.json"), false) != 0 { return false; }
    let path = store::snapshot_path(root, id);
    var installed: u8[>..] = [];
    if stat_kind(path, false) != 0 {
        if !store::read_bounded(path, store::MAX_HISTORY, installed) || installed.len == 0 { return false; }
    }
    if installed[..] != prior { return false; }
    let wal = config::join_path(root, WAL);
    if stat_kind(wal, false) == 0 && (!append_file(wal, "") || !chmod(wal, 384)) { return false; }
    var rows: u8[>..] = [];
    var repairs: u8[>..] = [];
    if !store::read_bounded(wal, store::MAX_HISTORY, rows) { return false; }
    let old = if prior.len > 0 { effects::digest(SNAPSHOT, prior) } else { str("") };
    let seq = scan(rows, id, old, repairs);
    if seq < 1 { return false; }
    let now = time_ns() / 1000000;
    let digest = effects::digest(SNAPSHOT, snapshot);
    let intent = line(seq, id, digest, "intent", now);
    let committed = line(seq, id, digest, "committed", now + 1);
    if rows.len + repairs.len + intent.len + committed.len > store::MAX_HISTORY { return false; }
    if !append_file(wal, str(repairs[..], intent[..])) { return false; }
    if prior.len > 0 {
        // write_private calls write_file_atomic (F_FULLFSYNC + rename + dir sync), so no extra sync_file(path) is needed.
        if !sync_file(wal) || !store::write_private(path, snapshot) { return false; }
    } else {
        if !write_file(path, snapshot) || !chmod(path, 384) { return false; }
    }
    return append_file(wal, committed);
}
