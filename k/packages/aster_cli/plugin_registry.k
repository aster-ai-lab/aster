namespace plugincmd;
import std;
import os;
import path;
import time;
import json;
import toml;
import aster_os;
import aster_json;
import aster_core.config_paths;
import aster_core.store_files;
import .plugin_config;

struct Repo {
    key: const u8[:],
    item: json::Node?,
}

fn registry_path(home: const u8[:]) -> u8[>..] {
    for name in ["requirements.toml", "config.toml", "managed_config.toml"] {
        var raw: u8[>..] = [];
        var doc = toml::Doc { .. };
        var dir: u8[>..] = [];
        let file = config::join_path(home, name);
        if stat_kind(file, false) == 0 { continue; }
        if !store::read_bounded(file, 1048576, raw) || pluginprefs::parse(raw, doc) < 0 { return []; }
        if toml::get_str(doc, "plugins.install_dir", dir) && dir.len > 0 {
            if starts_with(dir, "~/") { return config::join_path(config::join_path(config::home(), dir[2..]), "registry.json"); }
            return config::join_path(dir, "registry.json");
        }
    }
    return config::join_path(config::join_path(home, "installed-plugins"), "registry.json");
}

fn string_field(item: json::Node?, name: const u8[:], optional: bool = false) -> bool {
    let field = json::member(item, name);
    if !field { return optional; }
    let _, present = json::as_string(field);
    if present { return true; }
    if optional && field {
        match field.val {
            Null => { return true; },
            _ => { return false; },
        }
    }
    return false;
}

fn registry(index: json::Node?, rows: Repo[>..]&) -> bool {
    let repos = json::member(index, "repos");
    let version = value::number(index, "version", -1);
    if version != 1 || !value::is_object(repos) { return false; }
    guard repos else { return false; }
    var repo = repos.first;
    while repo {
        if !safe_leaf(repo.key) { return false; }
        for previous in rows { if previous.key == repo.key { return false; } }
        let kind = json::member(repo, "kind");
        let plugins = json::member(repo, "plugins");
        let source = value::text(kind, "type");
        if !string_field(repo, "path") || !string_field(repo, "installed_at") || !string_field(repo, "updated_at") ||
           !value::is_object(plugins) || !string_field(kind, "subdir", true) { return false; }
        if source == "Git" {
            if !string_field(kind, "url") || !string_field(kind, "commit") || !string_field(kind, "git_ref", true) { return false; }
        } else if source != "Local" || !string_field(kind, "source_path") { return false; }
        if plugins {
            json::each(plugins) { plugin =>
                if !valid_name(plugin.key) || !value::is_object(plugin) || !string_field(plugin, "version", true) || !string_field(plugin, "subdir", true) {
                    return false;
                }
            }
        }
        let marketplace = json::member(repo, "marketplace");
        if value::is_object(marketplace) && (!string_field(marketplace, "source_display_name") ||
            !string_field(marketplace, "source_url_or_path") || !string_field(marketplace, "plugin_subdir")) { return false; }
        rows.push(Repo { key: repo.key, item: repo });
        repo .= repo.next;
    }
    sort(rows[..]) { a, b => compare(a.key, b.key) < 0 }
    return true;
}

fn source(repo: json::Node?) -> const u8[:] {
    let kind = json::member(repo, "kind");
    return value::text(kind, if value::text(kind, "type") == "Git" { "url" } else { "source_path" });
}

fn valid_name(name: const u8[:]) -> bool {
    if name.len == 0 || name.len > 64 || name[0] == '-' || name[name.len-1] == '-' { return false; }
    for c in name {
        if c != '-' && (c < 'a' || c > 'z') && (c < '0' || c > '9') { return false; }
    }
    return true;
}

const MAX_REGISTRY = 16777216;

fn safe_leaf(key: const u8[:]) -> bool {
    if key.len == 0 || key.len > 255 || key[0] == '.' { return false; }
    for c in key {
        if !ascii::is_alnum(c) && c != '-' && c != '_' && c != '.' { return false; }
    }
    return true;
}

fn safe_subdir(name: const u8[:]) -> bool {
    if name.len == 0 { return true; }
    if contains(name, '\\') || contains(name, ':') { return false; }
    for part in split(name, '/') {
        if part.len == 0 || part == "." || part == ".." { return false; }
        for c in part { if c < 32 || c == 127 { return false; } }
    }
    return true;
}

fn registry_lock(file: const u8[:]) -> u64 {
    let folder = path::dir(file);
    if !path::is_abs(folder) || !os::make_dir_all(folder) || stat_kind(folder, false) != 2 { return 0; }
    let lock = config::join_path(folder, "registry.lock");
    if (stat_kind(lock, false) == 0 && !append_file(lock, "")) || stat_kind(lock, false) != 1 { return 0; }
    for _ in 600 {
        let handle = filelock::acquire(lock, true);
        if handle != 0 { return handle; }
        sleep_ms(50);
    }
    return 0;
}

// Keep all unrelated metadata, including optional marketplace provenance.
fn save_registry(file: const u8[:], rows: const Repo[:], key: const u8[:], replacement: const u8[:]) -> bool {
    var wire = str("{\"version\":1,\"repos\":{");
    var first = true;
    for repo in rows {
        if key == repo.key { continue; }
        if !first { wire.push(','); }
        first = false;
        json::format_key(wire, repo.key);
        value::write(wire, repo.item);
    }
    if replacement.len > 0 {
        if !first { wire.push(','); }
        json::format_key(wire, key);
        wire.append(replacement);
    }
    wire.append("}}\n");
    if wire.len > MAX_REGISTRY { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let index, error = json::parse(wire, nodes, strings);
    var verified: Repo[>..] = [];
    if error.len > 0 || !registry(index, verified) { return false; }
    return store::write_private(file, wire);
}

fn within(file: const u8[:], base: const u8[:]) -> bool {
    return file == base || (base.len > 0 && file.len > base.len && starts_with(file, base) &&
        (path::is_sep(file[base.len]) || path::is_sep(base[base.len-1])));
}

fn plugin_root(folder: const u8[:], plugin: json::Node?) -> u8[>..] {
    let subdir = value::text(plugin, "subdir");
    if !safe_subdir(subdir) { return []; }
    return if subdir.len == 0 { str(folder) } else { config::join_path(folder, subdir) };
}

fn trust_paths(data: u8[>..]&, folder: const u8[:], plugins: json::Node?) -> bool {
    guard plugins else { return false; }
    json::each(plugins) { plugin =>
        let root = plugin_root(folder, plugin);
        if root.len == 0 || contains(root, '\n') || contains(root, '\r') { return false; }
        data.append(root[..]);
        data.push('\n');
    }
    return true;
}

fn listed(lines: const u8[:], key: const u8[:]) -> bool {
    if key.len == 0 { return false; }
    for line in split(lines, '\n') { if trim(line) == key { return true; } }
    return false;
}
