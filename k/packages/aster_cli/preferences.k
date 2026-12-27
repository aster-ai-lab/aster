namespace preferences;
import std;
import os;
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
