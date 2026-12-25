namespace memory;
import std;
import os;
import path;
import json;
import hash;
import aster_os;
import aster_vec;
import .value;
import .config;
import .store;
import .memory_view;

fn directory(configured: const u8[:], workspace: const u8[:]) -> u8[>..] {
    if configured.len > 0 {
        if path::is_abs(configured) { return str(configured); }
        return config::join_path(workspace, configured);
    }
    return config::join_path(workspace, ".aster/memory");
}

fn acquire(dir: const u8[:], root: const u8[:]) -> u64 {
    if !path::is_abs(dir) || dir.len > 7000 || contains(dir, 0) { return 0; }
    if !store::private_dir(dir) || !store::private_dir(root) { return 0; }
    let file = config::join_path(root, ".aster-vec.lock");
    if stat_kind(file, false) == 0 && !append_file(file, "") { return 0; }
    return filelock::acquire(file, true);
}

fn numbered(dir: const u8[:], prefix: const u8[:], number: i64) -> u8[>..] {
    let digits = str(number);
    return config::join_path(dir, str(prefix, "00000000000000000000"[..20 - digits.len], digits[..], ".bin"));
}

fn read_chain(segments: const u8[:], c: avec::Collection&, checksum: i64, view: View&) -> bool {
    var current = c.generation;
    var crc = checksum;
    var revision = c.revision;
    var layers: avec::Layer[>..] = [];
    var bodies: u8[>..] = [];
    loop {
        var data: u8[>..] = [];
        let file = numbered(segments, "snapshot-", current);
        if layers.len >= 4096 || !store::read_bounded(file, 33554432, data) ||
            bodies.len + data.len > 134217728 { return false; }
        var layer = avec::Layer { .. };
        if !avec::inspect_layer(data, current, crc, layer) || layer.revision > revision ||
            (layers.len == 0 && layer.revision != revision) { return false; }
        remember(view, file, data);
        revision = layer.revision;
        let offset = layer.start;
        layer.start = bodies.len;
        bodies.append(data[offset..]);
        layer.end = bodies.len;
        layers.push(layer);
        if layer.parent == 0 { break; }
        current = layer.parent;
        crc = layer.checksum;
    }
    var n = layers.len;
    while n > 0 {
        n--;
        let layer = layers[n];
        if !avec::apply_layer(c, bodies[layer.start..layer.end], layer.parent != 0) { return false; }
    }
    if layers.len > 1 { sort(c.docs[..]) { a, b => compare(a.id[..], b.id[..]) < 0 } }
    c.chain_bytes = bodies.len;
    c.base_crc = checksum;
    c.base_items = avec::active_count(c);
    c.base_revision = c.revision;
    return true;
}

fn committed_wal(file: const u8[:], size: i64, out: u8[>..]&) -> bool {
    if size == 0 { return true; }
    let fd = os_reader::open(file);
    if fd == 0 { return false; }
    defer os_reader::close(fd);
    while out.len < size {
        if os_reader::read(fd, out, min(size - out.len, 65536)) <= 0 { return false; }
    }
    return out.len == size;
}

fn read_collection(root: const u8[:], c: avec::Collection&) -> bool {
    var scratch = View { .. };
    return read_view(root, c, scratch);
}

fn read_view(root: const u8[:], c: avec::Collection&, view: View&) -> bool {
    let manifest = config::join_path(root, "manifest.json");
    let segments = config::join_path(root, "segments");
    let wal = config::join_path(root, "wal");
    if stat_kind(manifest, false) == 0 {
        return stat_kind(segments, false) == 0 && stat_kind(wal, false) == 0;
    }
    var raw: u8[>..] = [];
    if !store::read_bounded(manifest, 65536, raw) || stat_kind(segments, false) != 2 || stat_kind(wal, false) != 2 { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let m, err = json::parse(raw, nodes, decoded);
    if err.len > 0 || value::number(m, "format_version") != 4 || value::text(m, "collection_name") != "durable_memory" ||
        value::text(m, "schema_digest") != "1728fb23" { return false; }
    remember(view, manifest, raw);
    c.generation = value::number(m, "generation");
    c.revision = value::number(m, "checkpoint_revision", -1);
    c.sequence = value::number(m, "wal_active_seq");
    let start = value::number(m, "wal_checkpoint_seq", -1);
    let current = value::number(m, "revision", -1);
    let checksum = value::number(m, "docs_checksum", -1);
    if c.generation <= 0 || c.revision < 0 || current < c.revision || start < 0 || c.sequence <= start ||
        c.sequence - start > 4096 || max(max(c.generation, current), c.sequence) > 9007199254740991 { return false; }
    let committed = value::number(m, "wal_bytes_since_checkpoint", -1);
    if committed < 0 || committed > 33554432 || !read_chain(segments, c, checksum, view) { return false; }
    var remaining = 33554432;
    for i in start + 1..c.sequence + 1 {
        let file = numbered(wal, "wal-", i);
        if stat_kind(file, false) == 0 {
            if i == c.sequence && committed != 0 { return false; }
            remember(view, file, "", true);
            continue;
        }
        let info, valid = os::lstat(file);
        if !valid || info.kind != 1 { return false; }
        let size = if i == c.sequence { committed } else { info.size };
        if size < 0 || size > info.size || size > remaining { return false; }
        var bytes: u8[>..] = [];
        if !committed_wal(file, size, bytes) || !avec::replay_wal(c, bytes) { return false; }
        remember(view, file, bytes);
        remaining -= bytes.len;
    }
    return c.revision == current;
}

// Commit point is atomic publication of the new manifest. Old generations and
// logs are retained until a subsequent owner runs its normal reclamation.
fn publish(root: const u8[:], c: avec::Collection&) -> bool {
    let segments = config::join_path(root, "segments");
    let wal = config::join_path(root, "wal");
    if !store::private_dir(segments) || !store::private_dir(wal) { return false; }
    let generation = c.generation + 1;
    let revision = c.revision + 1;
    let seq = c.sequence + 1;
    let snapshot = numbered(segments, "snapshot-", generation);
    let next_wal = numbered(wal, "wal-", seq);
    let incremental = avec::can_delta(c);
    let bytes = if incremental { avec::delta(c) } else { avec::checkpoint(c) };
    if bytes.len > 33554432 || stat_kind(next_wal, false) != 0 ||
        !store::write_private(snapshot, bytes) { return false; }
    let body = str("{\"format_version\":4,\"collection_name\":\"durable_memory\",\"schema_digest\":\"1728fb23\",\"generation\":", generation,
        ",\"revision\":", revision, ",\"checkpoint_revision\":", revision, ",\"wal_active_seq\":", seq, ",\"wal_checkpoint_seq\":", c.sequence,
        ",\"wal_ops_since_checkpoint\":0,\"wal_bytes_since_checkpoint\":0,\"docs_checksum\":", hash::crc32(bytes), "}");
    if !store::write_private(config::join_path(root, "manifest.json"), body) { return false; }
    c.generation = generation;
    c.sequence = seq;
    c.revision = revision;
    c.base_revision = revision;
    c.base_crc = hash::crc32(bytes);
    c.base_items = avec::active_count(c);
    c.chain_bytes = if incremental { c.chain_bytes + bytes.len } else { bytes.len };
    for i in c.docs.len { c.docs[i].dirty = false; }
    return true;
}
