namespace provenance;
import std;
import json;
import .memory_record;
import .value;

struct Row {
    at: i64,
    size: i64,
    line: i64,
    length: i64,
}

root struct Index {
    data: u8[>..] = [],
    rows: Row[>..] = [],
    duplicates: u8[>..] = [],
    count: i64 = 0,
}

fn name(idx: const Index&, i: i64) -> const u8[:] {
    let row = idx.rows[i];
    return idx.data[row.at..row.at + row.size];
}

fn document(idx: const Index&, i: i64) -> const u8[:] {
    let row = idx.rows[i];
    return idx.data[row.line..row.line + row.length];
}

fn lookup(idx: const Index&, key: const u8[:]) -> i64 {
    for i in idx.rows.len { if name(idx, i) == key { return i; } }
    return -1;
}

fn add_key(out: u8[>..]&, key: const u8[:]) {
    if out.len > 0 { out.push(','); }
    json::format_string(out, key);
}

fn index(idx: Index&, key: const u8[:], row: json::Node?) -> bool {
    if key.len == 0 || key.len > 4096 || idx.data.len > 1048576 { return false; }
    let old = lookup(idx, key);
    var entry = Row { at: idx.data.len, size: key.len, line: idx.data.len + key.len, length: 0 };
    idx.data.append(key);
    if row { value::write(idx.data, row); }
    entry.length = idx.data.len - entry.line;
    if old >= 0 {
        idx.rows[old] = entry;
        if row { add_key(idx.duplicates, key); }
    } else { idx.rows.push(entry); }
    idx.count++;
    return true;
}

fn keys(node: json::Node?, out: u8[>..]&) -> bool {
    guard node else { return false; }
    let text, ok = json::as_string(node);
    if ok {
        if trim(text).len == 0 { return false; }
        out.append(text);
    } else {
        let _, number = json::as_f64(node);
        if !number { return false; }
        value::write(out, node);
    }
    return true;
}

fn records(idx: Index&, rows: json::Node?, id: const u8[:], gather: bool, fields: Index&) -> bool {
    guard rows else { return false; }
    if !value::is_array(rows) { return false; }
    json::each(rows) { row =>
        if !value::is_object(row) || idx.count >= 2048 { return false; }
        var key: u8[>..] = [];
        if !keys(json::member(row, id), key) || !index(idx, key, row) { return false; }
        if gather {
            json::each(row) { field =>
                if field.key != id && lookup(fields, field.key) < 0 && !index(fields, field.key, null) { return false; }
            }
            if fields.rows.len > 256 { return false; }
        }
    }
    return true;
}

recursive fn same(a: json::Node?, b: json::Node?, depth: i64 = 0) -> bool {
    guard a else { return !b; }
    guard b else { return false; }
    if depth > 64 { return false; }
    if value::is_object(a) && value::is_object(b) {
        var count = 0;
        json::each(a) { child =>
            if !same(child, json::member(b, child.key), depth + 1) { return false; }
            count++;
        }
        json::each(b) { _ => count--; }
        return count == 0;
    }
    if value::is_array(a) && value::is_array(b) {
        var i = a.first;
        var j = b.first;
        while i && j {
            if !same(i, j, depth + 1) { return false; }
            i .= i.next;
            j .= j.next;
        }
        return !i && !j;
    }
    return value::encode(a)[..] == value::encode(b)[..];
}

fn different(left: const u8[:], right: const u8[:], fields: const Index&, diff: u8[>..]&) -> bool {
    var src: json::Node[>..] = [];
    var dst: json::Node[>..] = [];
    var one: u8[>..] = [];
    var two: u8[>..] = [];
    let a, err = json::parse(left, src, one);
    let b, issue = json::parse(right, dst, two);
    if err.len > 0 || issue.len > 0 { return false; }
    for i in fields.rows.len {
        let field = name(fields, i);
        if !same(json::member(a, field), json::member(b, field)) { add_key(diff, field); }
    }
    return true;
}

fn evaluate(args: json::Node?, out: u8[>..]&) -> bool {
    if !memory::keys_valid(args, " action key source output compare_fields allow_derived_keys ") { return false; }
    let primary = value::text(args, "key");
    if trim(primary).len == 0 || primary.len > 256 { return false; }
    var a = Index { .. };
    var b = Index { .. };
    var allowed = Index { .. };
    var fields = Index { .. };
    let specified = json::member(args, "compare_fields");
    if specified {
        if !value::is_array(specified) { return false; }
        json::each(specified) { item =>
            let field, ok = json::as_string(item);
            if !ok || field.len > 256 || fields.count >= 64 || !index(fields, field, null) { return false; }
        }
    }
    let derived = json::member(args, "allow_derived_keys");
    if derived {
        if !value::is_array(derived) { return false; }
        json::each(derived) { item =>
            var key: u8[>..] = [];
            if allowed.count >= 256 || !keys(item, key) || !index(allowed, key, null) { return false; }
        }
    }
    if !records(a, json::member(args, "source"), primary, fields.count == 0, fields) ||
       !records(b, json::member(args, "output"), primary, false, fields) { return false; }
    var missing: u8[>..] = [];
    var unexpected: u8[>..] = [];
    var changed: u8[>..] = [];
    var order: i64[>..] = [];
    for i in a.rows.len { order.push(i); }
    sort(order[..]) { x, y => compare(name(a, x), name(a, y)) < 0 }
    for i in order {
        let key = name(a, i);
        let other = lookup(b, key);
        if other < 0 { add_key(missing, key); continue; }
        var diff: u8[>..] = [];
        if !different(document(a, i), document(b, other), fields, diff) { return false; }
        if diff.len > 0 {
            if changed.len > 0 { changed.push(','); }
            format(changed, "{\"key\":", value::quoted(key)[..], ",\"fields\":[", diff[..], "]}");
            if changed.len > 1048576 { return false; }
        }
    }
    order.clear();
    for i in b.rows.len { order.push(i); }
    sort(order[..]) { x, y => compare(name(b, x), name(b, y)) < 0 }
    for i in order {
        let key = name(b, i);
        if lookup(a, key) < 0 && lookup(allowed, key) < 0 { add_key(unexpected, key); }
    }
    let valid = a.duplicates.len + b.duplicates.len + missing.len + unexpected.len + changed.len == 0;
    format(out, "{\"valid\":", valid, ",\"sourceRecords\":", a.count, ",\"outputRecords\":", b.count,
        ",\"missing\":[", missing[..], "],\"unexpected\":[", unexpected[..], "],\"duplicateSourceKeys\":[", a.duplicates[..],
        "],\"duplicateOutputKeys\":[", b.duplicates[..], "],\"changed\":[", changed[..], "]}");
    return true;
}
