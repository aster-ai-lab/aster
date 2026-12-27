// Plugin preferences share the CLI's user TOML and config-init lock.
namespace pluginprefs;
import std;
import os;
import path;
import time;
import toml;
import json;
import text.unicode;
import aster_os;
import aster_core.config_paths;
import aster_core.store_files;
import .preferences;

const LIMIT = 1048576;

// The standard library reads ordinary tables. Number each source in an
// in-memory projection so unrelated plugin preferences remain addressable.
fn parse(source: const u8[:], doc: toml::Doc&) -> i64 {
    if source.len > LIMIT || !unicode::valid_utf8(source) { return -1; }
    if find(source, "[[") < 0 { return if toml::parse(source, doc) { 0 } else { -1 }; }
    var count = 0;
    var normalized: u8[>..] = [];
    for line in split(source, '\n') {
        let row = trim(line);
        if !starts_with(row, "[[") { format(normalized, line, "\n"); continue; }
        var key: u8[>..] = [];
        var at = 2;
        if !toml::parse_key_path(row, at, key) || key[..] != "marketplace.sources" ||
           !starts_with(row[at..], "]]") { return -1; }
        let tail = trim(row[at+2..]);
        if tail.len > 0 && tail[0] != '#' { return -1; }
        format(normalized, "[marketplace.sources.", count, "]\n");
        count++;
    }
    return if toml::parse(normalized, doc) { count } else { -1 };
}

fn change_list(doc: toml::Doc&, key: const u8[:], name: const u8[:], adding: bool, out: u8[>..]&) -> bool {
    let count = if toml::has(doc, key) { toml::array_len(doc, key) } else { 0 };
    if count < 0 { return false; }
    var found = false;
    out.push('[');
    for i in count {
        var value: u8[>..] = [];
        if !toml::array_get_str(doc, key, i, value) { return false; }
        if name == value[..] {
            found = true;
            if !adding { continue; }
        }
        if out.len > 1 { out.append(", "); }
        json::format_string(out, value);
    }
    if !found && adding {
        if out.len > 1 { out.append(", "); }
        json::format_string(out, name);
    }
    out.push(']');
    if found == adding { out.clear(); }
    return true;
}

fn rewrite(source: const u8[:], name: const u8[:], enable: bool, out: u8[>..]&) -> bool {
    var doc = toml::Doc { .. };
    if parse(source, doc) < 0 || toml::has(doc, "plugins") { return false; }
    var on: u8[>..] = [];
    var off: u8[>..] = [];
    if !change_list(doc, "plugins.enabled", name, enable, on) ||
       !change_list(doc, "plugins.disabled", name, !enable, off) { return false; }
    if on.len == 0 && off.len == 0 { out.append(source); return true; }
    let target = if enable { "enabled" } else { "disabled" };
    let append = !toml::has(doc, str("plugins.", target));
    let added = if enable { on[..] } else { off[..] };
    let nl = if find(source, "\r\n") < 0 { "\n" } else { "\r\n" };
    var section: u8[>..] = [];
    var consumed = 0;
    var inserted = false;
    while consumed < source.len {
        let lf = find(source[consumed..], "\n");
        let end = if lf < 0 { source.len } else { consumed + lf + 1 };
        let line = source[consumed..end];
        consumed = end;
        let row = trim(line);
        if row.len > 0 && row[0] == '[' {
            section.clear();
            if !starts_with(row, "[[") {
                var at = 1;
                if !toml::parse_key_path(row, at, section) { return false; }
            }
            out.append(line);
            if section[..] == "plugins" && append {
                if !ends_with(line, "\n") { out.append(nl); }
                format(out, target, " = ", added, nl);
                inserted = true;
            }
            continue;
        }
        if section[..] == "plugins" && row.len > 0 && row[0] != '#' {
            var at = 0;
            var key: u8[>..] = [];
            if !toml::parse_key_path(row, at, key) || at >= row.len || row[at] != '=' { return false; }
            let replacement = if key[..] == "enabled" { on[..] } else if key[..] == "disabled" { off[..] } else { "" };
            if replacement.len > 0 {
                // Never replace part of a multiline or compound assignment.
                var one = toml::Doc { .. };
                if !toml::parse(row, one) || toml::array_len(one, key) < 0 { return false; }
                format(out, key[..], " = ", replacement, nl);
                continue;
            }
        }
        out.append(line);
    }
    if append && !inserted {
        if out.len > 0 && out[out.len-1] != '\n' { out.append(nl); }
        if out.len > 0 { out.append(nl); }
        format(out, "[plugins]", nl, target, " = ", added, nl);
    }
    var check = toml::Doc { .. };
    var verify_on: u8[>..] = [];
    var verify_off: u8[>..] = [];
    return parse(out, check) >= 0 && change_list(check, "plugins.enabled", name, enable, verify_on) &&
        change_list(check, "plugins.disabled", name, !enable, verify_off) && verify_on.len == 0 && verify_off.len == 0;
}

fn set(home: const u8[:], name: const u8[:], enable: bool) -> bool {
    let file = config::join_path(home, "config.toml");
    let lock = config::join_path(home, ".config-init.lock");
    if !os::make_dir_all(home) || (stat_kind(lock, false) == 0 && !append_file(lock, "")) { return false; }
    if stat_kind(lock, false) != 1 { return false; }
    var handle: u64 = 0;
    for _ in 50 {
        handle = filelock::acquire(lock, true);
        if handle != 0 { break; }
        sleep_ms(20);
    }
    if handle == 0 { return false; }
    defer filelock::release(handle);
    var current: u8[>..] = [];
    var updated: u8[>..] = [];
    let exists = stat_kind(file, false) != 0;
    if exists {
        if !store::read_bounded(file, LIMIT, current) { return false; }
    }
    return rewrite(current, name, enable, updated) && preferences::publish(file, current, updated, exists);
}
