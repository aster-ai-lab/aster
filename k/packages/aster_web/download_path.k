namespace download;
import std;
import text.unicode;
import url;
import .markup;

fn header(headers: const u8[:], key: const u8[:]) -> const u8[:] {
    for line in split(headers, '\n') {
        let name, data, found = split_once(line, ':');
        if found && web::lower(trim(name))[..] == key { return trim(data); }
    }
    return "";
}

fn safe_name(candidate: const u8[:]) -> u8[>..] {
    var clean: u8[>..] = [];
    for c in trim(candidate) {
        clean.push(if c < 32 || c == 127 || contains("<>:\"/\\|?*", c) { '_' } else { c });
    }
    while clean.len > 0 && (clean[clean.len - 1] == '.' || clean[clean.len - 1] == ' ') { clean.pop(); }
    if clean.len == 0 || !unicode::valid_utf8(clean) { return str("download.bin"); }
    let stem, _, _ = split_once(clean[..], '.');
    let base = web::lower(stem);
    let reserved = base[..] == "nul" || base[..] == "aux" || base[..] == "prn" || base[..] == "con" ||
        (base.len == 4 && (base[..3] == "com" || base[..3] == "lpt") && base[3] >= '1' && base[3] <= '9');
    var out = str(if reserved { "_" } else { "" });
    let available = 240 - out.len;
    if clean.len > available {
        var suffix = clean.len;
        for c, i in clean { if c == '.' && i > 0 && clean.len - i <= 32 { suffix = i; } }
        out.append(unicode::truncate_utf8(clean[..suffix], available - (clean.len - suffix)));
        out.append(clean[suffix..]);
    } else { out.append(clean[..]); }
    return out;
}

fn filename(disposition: const u8[:], path: const u8[:]) -> u8[>..] {
    var quoted = false;
    var escaped = false;
    var start = 0;
    var plain: u8[>..] = [];
    for i in disposition.len + 1 {
        let c = if i == disposition.len { ';' } else { disposition[i] };
        if escaped { escaped = false; continue; }
        if c == '\\' && quoted { escaped = true; continue; }
        if c == '"' { quoted = !quoted; continue; }
        if c != ';' || quoted { continue; }
        let name, raw, valid = split_once(disposition[start..i], '=');
        start = i + 1;
        if !valid { continue; }
        let key = web::lower(trim(name));
        let field = trim(raw);
        let value = if field.len > 1 && field[0] == '"' && field[field.len - 1] == '"' { field[1..field.len - 1] } else { field };
        if key[..] == "filename*" {
            let encoding, rest, e = split_once(value, 39);
            let _, encoded, l = split_once(rest, 39);
            var decoded: u8[>..] = [];
            if e && l && web::lower(encoding)[..] == "utf-8" && url::percent_decode(encoded, decoded) &&
                unicode::valid_utf8(decoded) && decoded.len > 0 { return safe_name(decoded); }
        }
        if key[..] == "filename" && plain.len == 0 { plain.append(value); }
    }
    if plain.len > 0 { return safe_name(plain); }
    let route, query, has = split_once(path, '?');
    if has {
        for pair in split(query, '&') {
            let key, value, ok = split_once(pair, '=');
            let label = web::lower(key);
            var decoded: u8[>..] = [];
            if ok && (label[..] == "file" || label[..] == "filename") && url::percent_decode_query(value, decoded) &&
                trim(decoded[..]).len > 0 { return safe_name(decoded); }
        }
    }
    var segment: u8[>..] = [];
    for part in split(route, '/') {
        if part.len > 0 { segment.clear(); segment.append(part); }
    }
    var decoded: u8[>..] = [];
    if url::percent_decode(segment, decoded) { return safe_name(decoded); }
    return str("download.bin");
}
