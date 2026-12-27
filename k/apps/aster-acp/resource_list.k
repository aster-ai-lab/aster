import std;
import os;
import path;
import json;
import text.unicode;
import aster_core;
import aster_os;

struct ResourceList {
    count: i64 = 0,
    truncated: bool = false,
    data: u8[>..] = [],
}

fn resource_row(rows: ResourceList&, name: const u8[:], detail: const u8[:]) {
    if rows.truncated || !resource_key(name) { return; }
    var text: u8[>..] = [];
    for c in unicode::truncate_utf8(detail, 1024) {
        text.push(if c < 32 || c == 127 { ' ' } else { c });
    }
    let item = str("{\"name\":", value::quoted(name)[..], ",\"detail\":", value::quoted(text)[..], "}");
    if rows.count >= 512 || rows.data.len + item.len + 1 > 131072 { rows.truncated = true; return; }
    if rows.count > 0 { rows.data.push(','); }
    rows.data.append(item[..]);
    rows.count++;
}

fn catalog_file(run: const agent::Run&, base: const u8[:], relative: const u8[:], data: u8[>..]&, limit: i64 = 262144) -> bool {
    if !path::is_abs(base) || !plugin::regular(base, relative, false) { return false; }
    let file = config::join_path(base, relative);
    return !permissions::read_denied(run.denies, run.workspace, file) &&
        store::read_bounded(file, limit, data) && unicode::valid_utf8(data);
}

fn resource_key(name: const u8[:]) -> bool {
    if name.len == 0 || name.len > 256 || !unicode::valid_utf8(name) || trim(name) != name { return false; }
    each_utf8(name) { cp =>
        if cp < 32 || (cp >= 127 && cp <= 159) || (cp >= 8232 && cp <= 8238) || (cp >= 8294 && cp <= 8297) { return false; }
    }
    return true;
}

fn catalog_directory(run: const agent::Run&, base: const u8[:], relative: const u8[:], files: dirscan::Entry[>..]&) -> bool {
    if !path::is_abs(base) || !plugin::regular(base, relative, true) { return false; }
    let folder = config::join_path(base, relative);
    if permissions::read_denied(run.denies, run.workspace, folder) || !dirscan::read(folder, files) ||
       files.len > 2048 { return false; }
    sort(files[..]) { a,b => compare(a.name[..], b.name[..]) < 0 }
    return true;
}
