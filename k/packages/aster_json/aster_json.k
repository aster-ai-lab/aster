namespace value;
import std;
import json;

fn text(node: json::Node?, key: const u8[:]) -> const u8[:] {
    let s, _ = json::as_string(json::member(node, key));
    return s;
}

fn flag(node: json::Node?, key: const u8[:]) -> bool {
    let b, _ = json::as_bool(json::member(node, key));
    return b;
}

fn number(node: json::Node?, key: const u8[:], fallback: i64 = 0) -> i64 {
    let n, ok = json::as_i64(json::member(node, key));
    if ok { return n; }
    return fallback;
}

fn is_array(node: json::Node?) -> bool {
    guard node else { return false; }
    match node.val {
        Arr => { return true; },
        _ => { return false; },
    }
}

fn is_object(node: json::Node?) -> bool {
    guard node else { return false; }
    match node.val {
        Obj => { return true; },
        _ => { return false; },
    }
}

fn quoted(s: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    json::format_string(out, s);
    return out;
}

recursive fn write(out: u8[>..]&, node: json::Node?, depth: i64 = 0) {
    guard node else { out.append("null"); return; }
    if depth > 128 { out.append("null"); return; }
    match node.val {
        Null => { out.append("null"); },
        Bool x => { json::format_bool(out, x.v); },
        Int x => { json::format_int(out, x.v); },
        Num x => { json::format_number(out, x.v); },
        Str x => { json::format_string(out, x.s); },
        Arr => {
            out.push('[');
            var c = node.first;
            while c {
                write(out, c, depth + 1);
                c .= c.next;
                if c { out.push(','); }
            }
            out.push(']');
        },
        Obj => {
            out.push('{');
            var c = node.first;
            while c {
                json::format_key(out, c.key);
                write(out, c, depth + 1);
                c .= c.next;
                if c { out.push(','); }
            }
            out.push('}');
        },
    }
}

fn encode(node: json::Node?) -> u8[>..] {
    var out: u8[>..] = [];
    write(out, node);
    return out;
}

fn fields(node: json::Node?, keys: const u8[:]) -> bool {
    guard node else { return false; }
    if !is_object(node) { return false; }
    var seen: u8[>..] = [];
    json::each(node) { field =>
        let label = str(" ", field.key, " ");
        if field.key.len == 0 || contains(field.key, ' ') || find(keys, label) < 0 || find(seen, label) >= 0 { return false; }
        seen.append(label[..]);
    }
    return true;
}
