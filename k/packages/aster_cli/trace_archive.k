// Trace archives use the GNU header and LongLink convention of the pager.
namespace tracearchive;
import std;
import os;
import time;
import archive.tar;
import aster_os;
import aster_core.config_paths;
import aster_core.store_files;
import .command_output;

const LIMIT = 536870912;
const MEMORY_LIMIT = 16777216;

fn header(out: u8[>..]&, name: const u8[:], length: i64, long_name: bool) {
    var bytes: u8[512] = [0; 512];
    for i in min(100, name.len) { bytes[i] = name[i]; }
    tar::write_octal(bytes[100..108], 420, 7);
    if long_name {
        tar::write_octal(bytes[108..116], 0, 7);
        tar::write_octal(bytes[116..124], 0, 7);
        bytes[156] = 'L';
    }
    tar::write_octal(bytes[124..136], length, 11);
    tar::write_octal(bytes[136..148], if long_name { 0 } else { time::now_unix() }, 11);
    for i in 7 { bytes[257+i] = "ustar  "[i]; }
    var sum = 256;
    for b in bytes { sum += b; }
    tar::write_octal(bytes[148..156], sum, 7);
    out.append(bytes[..]);
}

fn add(out: u8[>..]&, name: const u8[:], data: const u8[:]) -> bool {
    if name.len > 65536 || out.len > LIMIT - data.len - name.len - 2048 { return false; }
    if name.len > 100 {
        header(out, "././@LongLink", name.len + 1, true);
        out.append(name);
        out.push(0);
        out.resize(tar::tar_padded_size(out.len), 0);
    }
    header(out, name, data.len, false);
    out.append(data);
    out.resize(tar::tar_padded_size(out.len), 0);
    return true;
}

struct Pending { offset: i64, kind: i32 }

fn directory(out: u8[>..]&, root: const u8[:], prefix: const u8[:]) -> i32 {
    var jobs: Pending[>..] = [];
    var names: u8[>..] = [];
    jobs.push(Pending { offset: 0, kind: 2 });
    while jobs.len > 0 {
        let job = jobs[jobs.len - 1];
        jobs.resize(jobs.len - 1, job);
        let relative = str(names[job.offset..]);
        names.resize(job.offset, 0);
        let path = if relative.len == 0 { str(root) } else { config::join_path(root, relative) };
        if job.kind == 2 {
            var items: dirscan::Entry[>..] = [];
            if !dirscan::read(path, items) { return cmdout::fail(str("Failed to read ", path[..])); }
            // Push in reverse to preserve depth-first directory enumeration order.
            for i in items.len {
                let item = items[items.len - 1 - i];
                if item.kind != 1 && item.kind != 2 { continue; }
                if relative.len == 0 && (item.name[..] == "trace_config.json" ||
                    item.name[..] == "export_metadata.json" || item.name[..] == "memtrace") { continue; }
                if contains(item.name, '\\') || contains(item.name, ':') || item.name[..] == "." || item.name[..] == ".." {
                    return cmdout::fail("Invalid trace archive entry");
                }
                if names.len + relative.len + item.name.len >= LIMIT { return cmdout::fail("Too many trace files"); }
                jobs.push(Pending { offset: names.len, kind: item.kind });
                if relative.len > 0 { names.append(relative[..]); names.push('/'); }
                names.append(item.name[..]);
            }
        } else {
            var data: u8[>..] = [];
            if !store::read_bounded(path, LIMIT - out.len, data) {
                return cmdout::fail(str("Failed to read ", path[..]));
            }
            if !add(out, str(prefix, "/", relative[..]), data) { return cmdout::fail("Session trace archive too large"); }
        }
    }
    return 0;
}

struct Trace {
    name: u8[..1024] = "",
    stem: i64 = 0,
    dump: bool = false,
    seq: u64 = 0,
    latest: i64 = 0,
}

fn recognize(item: Trace&, name: const u8[:]) -> bool {
    let marker = find(name, "-jemalloc-");
    if marker >= 0 {
        if !ends_with(name, ".txt") || marker + 10 >= name.len - 4 { return false; }
        let seq, ok = parse_uint(name[marker+10..name.len-4]);
        if !ok { return false; }
        item.stem = marker;
        item.dump = true;
        item.seq = seq;
    } else if ends_with(name, ".jsonl") { item.stem = name.len - 6; }
    else if ends_with(name, ".jsonl.1") { item.stem = name.len - 8; }
    else { return false; }
    let stem = name[..item.stem];
    let sep = find(stem, "-");
    if sep <= 0 || sep + 1 >= stem.len { return false; }
    let _, valid = parse_uint(stem[..sep]);
    let pid, ok = parse_uint(stem[sep+1..]);
    if !valid || !ok || pid > 4294967295 { return false; }
    item.name.append(name);
    return true;
}

fn memory(out: u8[>..]&, home: const u8[:], prefix: const u8[:]) -> i64 {
    let root = config::join_path(home, "memtrace");
    var items: dirscan::Entry[>..] = [];
    if !dirscan::read(root, items) { return 0; }
    var candidates: Trace[>..] = [];
    for item in items {
        var trace = Trace { .. };
        if item.kind != 1 || !recognize(trace, item.name) { continue; }
        let stat, ok = os::lstat(config::join_path(root, item.name));
        if !ok || stat.kind != 1 { continue; }
        trace.latest = stat.mtime;
        candidates.push(trace);
    }
    // A rotated file and its dumps share the most recent activity of the stem.
    sort(candidates[..]) { a, b => compare(a.name[..a.stem], b.name[..b.stem]) < 0 }
    var start = 0;
    while start < candidates.len {
        let first = candidates[start];
        var end = start + 1;
        var modified = first.latest;
        while end < candidates.len && candidates[end].name[..candidates[end].stem] == first.name[..first.stem] {
            modified = max(modified, candidates[end].latest);
            end++;
        }
        for i in start..end { candidates[i].latest = modified; }
        start = end;
    }
    sort(candidates[..]) { a, b => earlier(a, b) }
    var count = 0;
    var remaining = MEMORY_LIMIT;
    for row in candidates {
        if count >= 32 { break; }
        var data: u8[>..] = [];
        if !store::read_bounded(config::join_path(root, row.name), remaining, data) { continue; }
        if !add(out, str(prefix, "/memtrace/", row.name[..]), data) { return -1; }
        remaining -= data.len;
        count++;
    }
    return count;
}

fn earlier(a: const Trace&, b: const Trace&) -> bool {
    if a.latest != b.latest { return a.latest > b.latest; }
    let order = compare(a.name[..a.stem], b.name[..b.stem]);
    if order != 0 { return order < 0; }
    if a.dump != b.dump { return !a.dump; }
    if a.seq != b.seq { return a.seq > b.seq; }
    return compare(a.name, b.name) < 0;
}
