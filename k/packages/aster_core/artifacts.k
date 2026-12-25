// Content-addressed tool outputs. The live turn owns one mailbox shared by
// its tool workers. At save time the entire array joins the snapshot WAL.
namespace artifacts;
import std;
import json;
import sync;
import channel;
import crypto;
import .turn;
import .store;
import .policy;
import .value;

const ROOT = "aster://tool-output";
const PREFIX = "aster://tool-output/";
const MAX_BYTES = 16777216;
const MAX_ITEMS = 256;
const EMPTY = """{"artifacts":[],"retained_artifact_uris":[]}""";

fn address(path: const u8[:]) -> bool { return path == ROOT || starts_with(path, PREFIX); }

fn segment(c: u8) -> bool {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_';
}

// 0 invalid, 1 all, 2 tool, 3 single.
fn target(path: const u8[:]) -> i64 {
    if path == ROOT || path == PREFIX { return 1; }
    if !starts_with(path, PREFIX) { return 0; }
    let body = path[PREFIX.len..];
    let slash = find(body, "/");
    if slash == 0 { return 0; }
    let name = if slash < 0 { body } else { body[..slash] };
    for c in name { if !segment(c) { return 0; } }
    if slash < 0 { return 2; }
    let hex = body[slash + 1..];
    if hex.len != 64 { return 0; }
    for c in hex { if (c < '0' || c > '9') && (c < 'a' || c > 'f') { return 0; } }
    return 3;
}

fn sanitized(tool: const u8[:]) -> u8[>..] {
    var result: u8[>..] = [];
    each_utf8(tool) { cp =>
        if cp < 128 && segment(cp as! u8) { result.push(cp as! u8); }
        else { result.push('_'); }
    }
    return result;
}

fn uri(tool: const u8[:], data: const u8[:]) -> u8[>..] {
    var id = str(PREFIX, sanitized(tool)[..], "/");
    var hash: u8[>..] = [];
    crypto::sha256_hex(data, hash);
    id.append(hash[..]);
    return id;
}

fn identifier(path: const u8[:]) -> u8[>..] {
    let slug = path[PREFIX.len..path.len - 65];
    return str("tool-output:", slug, ":", path[path.len - 64..]);
}

struct Entry {
    path: u8[..384] = "",
    tool: u8[..256] = "",
    offset: i64,
    length: i64,
    shown: i64,
    pinned: bool,
    evicted: bool = false,
}

root struct Bag {
    entries: Entry[>..] = [],
    bytes: u8[>..] = [],
    pins: u8[>..] = [],
    used: i64 = 0,
    live: i64 = 0,
}

fn data(bag: const Bag&, item: const Entry&) -> const u8[:] {
    return bag.bytes[item.offset..item.offset + item.length];
}

fn add(bag: Bag&, tool: const u8[:], path: const u8[:], content: const u8[:], shown: i64, pinned: bool, importing: bool) -> bool {
    if tool.len == 0 || tool.len > 256 || path.len > 384 || content.len > MAX_BYTES || shown < 0 || shown > content.len { return false; }
    for entry in bag.entries {
        if !entry.evicted && entry.path[..] == path {
            return !importing && entry.tool[..] == tool && data(bag, entry) == content;
        }
    }
    var row = Entry { offset: bag.bytes.len, length: content.len, shown: shown, pinned: pinned, .. };
    row.path.append(path);
    row.tool.append(tool);
    if importing && !policy::room_for_output(bag.live, bag.used, content.len) { return false; }
    for &older in bag.entries {
        if policy::room_for_output(bag.live, bag.used, content.len) { break; }
        if !older.pinned && !older.evicted {
            older.evicted = true;
            bag.live--;
            bag.used -= older.length;
        }
    }
    if !policy::room_for_output(bag.live, bag.used, content.len) { return false; }
    bag.entries.push(row);
    bag.bytes.append(content);
    bag.used += content.len;
    bag.live++;
    return true;
}

fn pinned(roots: json::Node?, path: const u8[:]) -> bool {
    guard roots else { return false; }
    json::each(roots) { pin =>
        let name, valid = json::as_string(pin);
        if valid && name == path { return true; }
    }
    return false;
}

fn decode(record: json::Node?, bag: Bag&) -> bool {
    let roots = json::member(record, "retained_artifact_uris");
    if roots {
        if !value::is_array(roots) { return false; }
        value::write(bag.pins, roots);
    } else { bag.pins.append("[]"); }
    let array = json::member(record, "artifacts");
    guard array else { return value::is_object(record); }
    if !value::is_array(array) { return false; }
    json::each(array) { item =>
        let path = value::text(item, "artifact_uri");
        let tool = value::text(item, "tool_name");
        let content, valid = json::as_string(json::member(item, "content"));
        if !valid || tool.len > 256 || content.len > MAX_BYTES || value::number(item, "original_bytes", -1) != content.len ||
            path != uri(tool, content)[..] || target(path) != 3 || value::text(item, "artifact_id") != identifier(path)[..] ||
            !add(bag, tool, path, content, value::number(item, "shown_bytes", -1), pinned(roots, path), true) { return false; }
    }
    return true;
}

fn load(raw: const u8[:], bag: Bag&) -> bool {
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let root, error = json::parse(raw, nodes, buf);
    return error.len == 0 && decode(root, bag);
}

fn array_json(bag: const Bag&, out: u8[>..]&) {
    out.push('[');
    var comma = false;
    for item in bag.entries {
        if item.evicted { continue; }
        if comma { out.push(','); }
        comma = true;
        format(out, "{\"artifact_id\":", value::quoted(identifier(item.path))[..], ",\"artifact_uri\":", value::quoted(item.path)[..],
            ",\"tool_name\":", value::quoted(item.tool)[..], ",\"content\":", value::quoted(data(bag, item))[..],
            ",\"original_bytes\":", item.length, ",\"shown_bytes\":", item.shown, "}");
    }
    out.push(']');
}

fn publish(slot: channel::ByteChannel, bag: const Bag&) -> bool {
    var encoded = str("{\"artifacts\":");
    array_json(bag, encoded);
    format(encoded, ",\"retained_artifact_uris\":", bag.pins[..], "}");
    return encoded.len <= store::MAX_HISTORY && channel::try_send(slot, encoded) == 1;
}

fn restore(record: json::Node?, slot: channel::ByteChannel) -> bool {
    let entries = json::member(record, "artifacts");
    let pins = json::member(record, "retained_artifact_uris");
    if (!entries || (value::is_array(entries) && !entries.first)) && (!pins || (value::is_array(pins) && !pins.first)) { return true; }
    var bag = Bag { .. };
    return decode(record, bag) && (slot.id == 0 || publish(slot, bag));
}

fn retrieve(run: const agent::Run&, bag: Bag&) -> bool {
    if run.outputs.id == 0 || run.output_lock.h == 0 { return false; }
    var raw: u8[>..] = [];
    sync::mutex_lock(run.output_lock);
    let code = channel::try_recv(run.outputs, raw);
    let ok = code == 0 || (code == 1 && channel::try_send(run.outputs, raw) == 1);
    sync::mutex_unlock(run.output_lock);
    return ok && load(if code == 0 { EMPTY } else { raw[..] }, bag);
}

fn retain(run: const agent::Run&, tool: const u8[:], content: const u8[:], shown: i64, path: u8[>..]&) -> bool {
    if run.outputs.id == 0 || run.output_lock.h == 0 || content.len > MAX_BYTES { return false; }
    var bag = Bag { .. };
    var raw: u8[>..] = [];
    let name = uri(tool, content);
    sync::mutex_lock(run.output_lock);
    defer sync::mutex_unlock(run.output_lock);
    let code = channel::try_recv(run.outputs, raw);
    if code < 0 { return false; }
    let ok = load(if code == 0 { EMPTY } else { raw[..] }, bag) &&
        add(bag, tool, name, content, shown, false, false) && publish(run.outputs, bag);
    if !ok {
        if code == 1 && channel::try_send(run.outputs, raw) != 1 { channel::close(run.outputs); }
        return false;
    }
    path.append(name[..]);
    return true;
}

fn snapshot_array(run: const agent::Run&, out: u8[>..]&) -> bool {
    var bag = Bag { .. };
    if !retrieve(run, bag) { return false; }
    array_json(bag, out);
    return true;
}
