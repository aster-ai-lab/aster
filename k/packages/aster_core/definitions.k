// User-defined roles provide instructions only. They never grant tools,
// change credentials, or weaken the parent session's permission rules.
namespace definitions;
import std;
import os;
import path;
import toml;
import text.unicode;
import aster_os;
import aster_skills;
import .config_paths;
import .store_files;
import .worker_profiles;
import .permission_rules;

fn name_ok(name: const u8[:]) -> bool {
    if name.len == 0 || name.len > 64 || workers::builtin(name) || name == "skill" || !ascii::is_alnum(name[0]) { return false; }
    for c in name { if !ascii::is_alnum(c) && c != '-' && c != '_' { return false; } }
    return true;
}

fn filename(name: const u8[:], persona: bool) -> u8[>..] {
    if !name_ok(name) { return []; }
    return str(name, if persona { ".toml" } else { ".md" });
}

fn folder(root: const u8[:], persona: bool) -> u8[>..] {
    return config::join_path(root, if persona { "personas" } else { "agents" });
}

fn parse(raw: const u8[:], name: const u8[:], persona: bool, spec: workers::Spec&) -> bool {
    if !name_ok(name) || raw.len == 0 || raw.len > 65536 || contains(raw, 0) || !unicode::valid_utf8(raw) { return false; }
    var description: u8[>..] = [];
    var prompt: u8[>..] = [];
    if persona {
        var doc = toml::Doc { .. };
        if !toml::parse(raw, doc) || !toml::get_str(doc, "instructions", prompt) { return false; }
        let described = toml::get_str(doc, "description", description);
        if doc.entries.len != (if described { 2 } else { 1 }) { return false; }
    } else {
        var doc = skill::Document { .. };
        if !skill::parse(raw, name, doc) || doc.name[..] != name { return false; }
        // Reject unsupported authority-bearing fields instead of silently
        // treating a constrained agent as a more powerful one.
        var header = false;
        for line in split(raw, '\n') {
            if trim(line) == "---" {
                if header { break; }
                header = true;
            } else if header && trim(line).len != 0 && !starts_with(trim(line), "#") {
                let key, _, found = split_once(line, ':');
                if !found || (key != "name" && key != "description") { return false; }
            }
        }
        if !header { return false; }
        description.append(doc.description[..]);
        prompt.append(doc.content[..]);
    }
    if trim(prompt[..]).len == 0 || prompt.len > spec.prompt.cap { return false; }
    each_utf8(prompt) { cp =>
        if (cp < 32 && cp != 9 && cp != 10 && cp != 13) || (cp >= 127 && cp <= 159) { return false; }
    }
    if description.len == 0 {
        let line, _, _ = split_once(trim(prompt[..]), '\n');
        description.append(unicode::truncate_utf8(line, 256));
    }
    if description.len > spec.description.cap { return false; }
    each_utf8(description) { cp => if cp < 32 || (cp >= 127 && cp <= 159) { return false; } }
    spec.name.append(name);
    spec.description.append(description[..]);
    spec.prompt.append(prompt[..]);
    return workers::valid(spec, "");
}

fn read(root: const u8[:], name: const u8[:], persona: bool, data: u8[>..]&) -> bool {
    let dir = folder(root, persona);
    return name_ok(name) && path::is_abs(root) && stat_kind(root, false) == 2 && stat_kind(dir, false) == 2 &&
        store::read_bounded(config::join_path(dir, filename(name, persona)), 65536, data);
}

fn catalog(root: const u8[:], persona: bool, workspace: const u8[:], denies: const u8[:],
           profiles: workers::Spec[>..]&) {
    let dir = folder(root, persona);
    if !path::is_abs(root) || stat_kind(root, false) != 2 || stat_kind(dir, false) != 2 ||
       permissions::read_denied(denies, workspace, dir) { return; }
    var files: dirscan::Entry[>..] = [];
    if !dirscan::read(dir, files) || files.len > 2048 { return; }
    sort(files[..]) { a,b => compare(a.name[..], b.name[..]) < 0 }
    let suffix = if persona { ".toml" } else { ".md" };
    var remaining = 4194304;
    for file in files {
        if profiles.len >= workers::MAX_WORKERS { return; }
        let leaf = file.name[..];
        if file.kind != 1 || !ends_with(leaf, suffix) { continue; }
        let name = leaf[..leaf.len - suffix.len];
        if !name_ok(name) || workers::index(profiles, name, true) >= 0 ||
           permissions::read_denied(denies, workspace, config::join_path(dir, leaf)) { continue; }
        var raw: u8[>..] = [];
        if !read(root, name, persona, raw) { continue; }
        remaining -= raw.len;
        if remaining < 0 { return; }
        var item = workers::Spec { name: "", description: "", .. };
        if parse(raw, name, persona, item) { profiles.push(item); }
    }
}
