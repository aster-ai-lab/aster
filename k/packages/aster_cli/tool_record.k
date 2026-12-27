// Disk records have closed schemas. An invalid record must not turn into an
// absent installation or an unused version during a destructive operation.
namespace toolrecord;
import std;
import json;
import aster_json;

fn diagnostic(reason: u8[>..]&, file: const u8[:], raw: const u8[:], text: const u8[:], field: i64) -> bool {
    var end = raw.len;
    while end > 0 && json::is_space(raw[end-1]) { end--; }
    if field >= 0 {
        var reader = json::reader(raw);
        var index = 0;
        json::each_member(reader) { key =>
            if index == field {
                end = reader.pos - 1;
                while end > 0 && json::is_space(raw[end-1]) { end--; }
            }
            index++;
            json::skip(reader);
        }
    }
    var line = 1;
    var column = 0;
    for b in raw[..end] {
        if b == '\n' { line++; column = 0; }
        else { column++; }
    }
    let message = str(text, " at line ", line, " column ", column);
    format(reason, "parse tool record failed at ", file, ": ", message[..], ": ", message[..]);
    return false;
}

fn fields(doc: json::Node?, raw: const u8[:], file: const u8[:], keys: const u8[:][:], reason: u8[>..]&) -> bool {
    if !value::is_object(doc) { return false; }
    guard doc else { return false; }
    var seen: bool[>..] = [];
    seen.resize(keys.len, false);
    var field = 0;
    json::each(doc) { entry =>
        var slot = -1;
        for expected, i in keys { if entry.key == expected { slot = i; break; } }
        if slot < 0 {
            var detail = str("unknown field \x60", entry.key, "\x60, expected ");
            if keys.len > 2 { detail.append("one of "); }
            for key, i in keys {
                if i > 0 { detail.append(if keys.len == 2 { " or " } else { ", " }); }
                format(detail, "\x60", key, "\x60");
            }
            return diagnostic(reason, file, raw, detail, field);
        }
        if seen[slot] {
            return diagnostic(reason, file, raw, str("duplicate field \x60", entry.key, "\x60"), field);
        }
        seen[slot] = true;
        field++;
    }
    for key, i in keys {
        if !seen[i] { return diagnostic(reason, file, raw, str("missing field \x60", key, "\x60"), -1); }
    }
    return true;
}
