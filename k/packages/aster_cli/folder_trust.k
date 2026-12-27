// An explicit grant belongs to the user store. A project's .aster directory
// is never consulted to decide whether that project is trusted.
namespace foldertrust;
import std;
import os;
import path;
import sync;
import time;
import toml;
import text.unicode;
import aster_os;
import aster_json;
import aster_core.config_paths;
import aster_core.git_tool;
import aster_core.store_files;

const LIMIT = 1048576;

fn eligible(dir: const u8[:], home: const u8[:]) -> bool {
    if !path::is_abs(dir) || path::dir(dir) == dir || dir == home || !unicode::valid_utf8(dir) { return false; }
    for c in dir { if c < 32 || c == 127 { return false; } }
    return true;
}

fn workspace(directory: const u8[:], out: u8[>..]&) -> bool {
    var source: u8[>..] = [];
    var home: u8[>..] = [];
    if !realpath(directory, source) || !is_dir(source) || !realpath(config::home(), home) || !eligible(source, home) { return false; }
    var info: u8[>..] = [];
    if gitops::invoke(source, "rev-parse\0--show-toplevel\0--path-format=absolute\0--git-common-dir",
                      sync::cancel_token_none(), info) {
        let work, common, found = split_once(info, '\n');
        var root: u8[>..] = [];
        var relative: u8[>..] = [];
        if !found || !realpath(trim(work), root) || !path::relative(root, source, relative) ||
           relative[..] == ".." || starts_with(relative, "../") || starts_with(relative, "..\\") ||
           path::is_abs(relative) { return false; }
        var shared: u8[>..] = [];
        if stat_kind(config::join_path(root, ".git"), false) == 1 && realpath(trim(common), shared) &&
           path::base(shared) == ".git" && eligible(path::dir(shared), home) {
            out.append(path::dir(shared));
            return true;
        }
        if eligible(root, home) { out.append(root[..]); return true; }
    }
    out.append(source[..]);
    return true;
}

fn change(source: const u8[:], key: const u8[:], now: i64, out: u8[>..]&) -> bool {
    var doc = toml::Doc { .. };
    if source.len > LIMIT || !unicode::valid_utf8(source) || !toml::parse(source, doc) || toml::has(doc, "folders") { return false; }
    let section = str("folders.", key);
    let setting = str(section[..], ".trusted");
    let when = str(section[..], ".decided_at");
    let trusted, known = toml::get_bool(doc, setting);
    let _, dated = toml::get_i64(doc, when);
    if (!known && toml::has(doc, setting)) || (!dated && toml::has(doc, when)) { return false; }
    if trusted && known { out.append(source); return true; }
    if !known {
        out.append(source);
        if source.len > 0 && !ends_with(source, "\n") { out.push('\n'); }
        format(out, "[folders.", value::quoted(key), "]\ntrusted = true\ndecided_at = ", now, "\n");
    } else {
        // Match the parsed table, preserving the other tables and comments.
        var active = false;
        var changed = false;
        var start = 0;
        for line in split(source, '\n') {
            let text = trim(line);
            let end = start + line.len;
            if starts_with(text, "[") {
                var at = 1;
                var name: u8[>..] = [];
                active = toml::parse_key_path(text, at, name) && name[..] == section[..];
            } else if active && text.len > 0 && text[0] != '#' {
                var at = 0;
                var name: u8[>..] = [];
                if !toml::parse_key_path(text, at, name) { return false; }
                if name[..] == "trusted" || name[..] == "decided_at" {
                    if name[..] == "trusted" {
                        out.append("trusted = true");
                        changed = true;
                        if !dated { format(out, "\ndecided_at = ", now); }
                    } else { format(out, "decided_at = ", now); }
                    let comment = find(line, "#");
                    if comment >= 0 { format(out, " ", line[comment..]); }
                    if end < source.len { out.push('\n'); }
                    start = end + 1;
                    continue;
                }
            }
            out.append(line);
            if end < source.len { out.push('\n'); }
            start = end + 1;
        }
        if !changed { return false; }
    }
    var result = toml::Doc { .. };
    if out.len > LIMIT || !toml::parse(out, result) { return false; }
    let value, saved = toml::get_bool(result, setting);
    let stamp, valid = toml::get_i64(result, when);
    return saved && value && valid && stamp == now;
}

fn grant(directory: const u8[:]) -> bool {
    var key: u8[>..] = [];
    if !workspace(directory, key) { return false; }
    let home = store::product_home();
    if !path::is_abs(home) || !store::private_dir(home) { return false; }
    let file = config::join_path(home, "trusted_folders.toml");
    let lock = str(file[..], ".lock");
    if stat_kind(lock, false) == 0 && !append_file(lock, "") { return false; }
    if stat_kind(lock, false) != 1 { return false; }
    let handle = filelock::acquire(lock, true);
    if handle == 0 { return false; }
    defer filelock::release(handle);
    var raw: u8[>..] = [];
    if stat_kind(file, false) != 0 && !store::read_bounded(file, LIMIT, raw) { return false; }
    var updated: u8[>..] = [];
    if !change(raw, key, time::wall_ns() / 1000000000, updated) { return false; }
    return raw[..] == updated[..] || store::write_private(file, updated);
}
