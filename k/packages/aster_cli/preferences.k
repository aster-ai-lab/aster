namespace preferences;
import std;
import os;
import toml;
import path;
import text.unicode;
import aster_json;
import aster_core.acl;
import aster_core.config_paths;
import aster_core.store_files;
import aster_core.capability;

const LIMIT = 1048576;

fn destination() -> u8[>..] {
    var explicit: u8[>..] = [];
    if env("ASTER_CONFIG", explicit) && explicit.len > 0 { return explicit; }
    var home: u8[>..] = [];
    if env("ASTER_HOME", home) && home.len > 0 {
        let direct = config::join_path(home, "config.acl");
        if file_exists(direct) { return direct; }
        let nested = config::join_path(home, ".aster/config.acl");
        if file_exists(nested) { return nested; }
        if path::base(home) == ".aster" { return direct; }
    }
    return config::join_path(config::home(), ".aster/config.acl");
}

fn save(file: const u8[:], model: const u8[:], effort: const u8[:]) -> bool {
    var source: u8[>..] = [];
    var target: u8[>..] = [];
    let exists = stat_kind(file, false) != 0;
    if exists {
        if !realpath(file, target) || !store::read_bounded(target, LIMIT, source) { return false; }
    } else { target.append(file); }
    var updated: u8[>..] = [];
    if !rewrite(source, model, effort, updated) { return false; }
    return publish(target, source, updated, exists);
}

fn publish(target: const u8[:], source: const u8[:], updated: const u8[:], exists: bool) -> bool {
    if updated == source { return true; }
    let mode = stat_mode(target, false);
    let parent = path::dir(target);
    if parent.len > 0 && !os::make_dir_all(parent) { return false; }
    if !exists { return store::write_private(target, updated); }
    return mode >= 0 && write_file_atomic(target, updated) && chmod(target, mode & 511);
}

// Walk top-level ACL tokens only. In particular, leave nested provider blocks,
// credentials, comments and env(...) expressions in their original byte ranges.
fn rewrite(source: const u8[:], model: const u8[:], effort: const u8[:], out: u8[>..]&) -> bool {
    var level: u8[..16] = "";
    let selected = if effort.len == 0 { "default" } else { effort };
    if source.len > LIMIT || !unicode::valid_utf8(source) || model.len == 0 ||
       !unicode::valid_utf8(model) || !config::set_effort(level, selected) { return false; }
    for c in model { if c < 32 || c == 127 { return false; } }
    var input = acl::Scanner { source: source, .. };
    var cursor = 0;
    var wrote_model = false;
    var wrote_effort = false;
    loop {
        let key = acl::next(input);
        if key.tag == 0 { break; }
        if key.tag == ',' { continue; }
        if key.tag != 'w' { return false; }
        let start = input.at - key.raw.len;
        var op = acl::next(input);
        if op.tag == '+' { op = acl::next(input); }
        if op.tag != '=' {
            while op.tag == 's' || op.tag == 'w' { op = acl::next(input); }
            if op.tag != '{' || !acl::group(input, op.tag) { return false; }
            continue;
        }
        var ignored: u8[>..] = [];
        if !acl::scalar(input, false, ignored) { return false; }
        let route = key.raw == "default_model" || key.raw == "defaultModel";
        if !route && key.raw != "reasoning_effort" && key.raw != "reasoningEffort" { continue; }
        out.append(source[cursor..start]);
        if route && !wrote_model {
            format(out, "default_model = ", value::quoted(model)[..]);
            wrote_model = true;
        } else if !route && !wrote_effort {
            format(out, "reasoning_effort = ", value::quoted(selected)[..]);
            wrote_effort = true;
        }
        cursor = input.at;
    }
    out.append(source[cursor..]);
    if !wrote_model || !wrote_effort {
        while out.len > 0 && is_space(out[out.len - 1]) { out.pop(); }
        if !wrote_model {
            if out.len != 0 { out.append("\n\n"); }
            format(out, "default_model = ", value::quoted(model)[..]);
        }
        if !wrote_effort {
            if out.len != 0 { out.append("\n\n"); }
            format(out, "reasoning_effort = ", value::quoted(selected)[..]);
        }
    }
    while ends_with(out, "\n\n\n") { out.pop(); }
    if !ends_with(out, "\n") { out.push('\n'); }
    return out.len <= LIMIT;
}

// The pager's display preferences live beside the permission pins. They are
// separate from the model and provider configuration in ASTER_CONFIG.
fn minimal_screen() -> bool {
    let file = config::join_path(store::product_home(), "config.toml");
    var source: u8[>..] = [];
    var doc = toml::Doc { .. };
    var mode: u8[>..] = [];
    if !store::read_bounded(file, LIMIT, source) || !unicode::valid_utf8(source) ||
        !toml::parse(source, doc) || !toml::get_str(doc, "ui.screen_mode", mode) { return false; }
    to_lower(mode[..]);
    return trim(mode) == "minimal";
}

fn save_screen(minimal: bool) -> bool {
    let file = config::join_path(store::product_home(), "config.toml");
    var source: u8[>..] = [];
    var target: u8[>..] = [];
    let exists = stat_kind(file, false) != 0;
    if exists {
        if !realpath(file, target) || !store::read_bounded(target, LIMIT, source) { return false; }
    } else { target.append(file); }
    var updated: u8[>..] = [];
    return rewrite_screen(source, minimal, updated) && publish(target, source, updated, exists);
}

fn rewrite_screen(source: const u8[:], minimal: bool, out: u8[>..]&) -> bool {
    var doc = toml::Doc { .. };
    if source.len > LIMIT || !unicode::valid_utf8(source) || !toml::parse(source, doc) { return false; }
    let value = if minimal { "minimal" } else { "fullscreen" };
    let nl = if find(source, "\r\n") >= 0 { "\r\n" } else { "\n" };
    var section: u8[>..] = [];
    var key: u8[>..] = [];
    var insert = -1;
    var dotted = false;
    var pos = 0;
    while pos < source.len {
        let offset = find(source[pos..], "\n");
        let end = if offset >= 0 { pos + offset + 1 } else { source.len };
        let row = source[pos..end];
        var at = 0;
        toml::skip_ws_and_comment(row, at);
        if at < row.len && row[at] == '[' {
            at++;
            section.clear();
            if !toml::parse_key_path(row, at, section) { return false; }
            if section[..] == "ui" { insert = end; }
        } else if at < row.len && row[at] != '\r' && row[at] != '\n' {
            key.clear();
            if !toml::parse_key_path(row, at, key) { return false; }
            if section.len == 0 && starts_with(key, "ui.") { dotted = true; }
            if (section[..] == "ui" && key[..] == "screen_mode") ||
                (section.len == 0 && key[..] == "ui.screen_mode") {
                toml::skip_ws(row, at);
                if at >= row.len || row[at] != '=' { return false; }
                at++;
                toml::skip_ws(row, at);
                let from = pos + at;
                var prior: u8[>..] = [];
                if !toml::parse_basic_str(row, at, prior) && !toml::parse_literal_str(row, at, prior) { return false; }
                out.append(source[..from]);
                format(out, "\"", value, "\"");
                out.append(source[pos + at..]);
                return out.len <= LIMIT;
            }
        }
        pos = end;
    }
    if insert >= 0 {
        out.append(source[..insert]);
        if out.len > 0 && out[out.len-1] != '\n' { out.append(nl); }
        format(out, "screen_mode = \"", value, "\"", nl, source[insert..]);
    } else if dotted {
        format(out, "ui.screen_mode = \"", value, "\"", nl, source);
    } else {
        out.append(source);
        if out.len > 0 && out[out.len-1] != '\n' { out.append(nl); }
        format(out, "[ui]", nl, "screen_mode = \"", value, "\"", nl);
    }
    return out.len <= LIMIT;
}
