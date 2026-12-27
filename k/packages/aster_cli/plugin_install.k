// Install a snapshot so source edits never change an already trusted plugin.
namespace plugincmd;
import std;
import os;
import path;
import uuid;
import crypto;
import time;
import json;
import aster_os;
import aster_json;
import aster_core.config_paths;
import aster_core.store_files;
import .plugin_git;
import .plugin_market;
import .command_output;
import .persistence;

fn digest8(text: const u8[:]) -> u8[>..] {
    var key: u8[>..] = [];
    crypto::sha256_hex(text, key);
    key.resize(8, 0);
    return key;
}

fn repo_key(origin: const u8[:], subdir: const u8[:]) -> u8[>..] {
    let identity = if subdir.len == 0 { str(origin) } else { str(origin, "#", subdir) };
    let leaf = path::base(if ends_with(identity, ".git") { identity[..identity.len-4] } else { identity[..] });
    var key: u8[>..] = [];
    for c in leaf {
        if key.len >= 100 { break; }
        if ascii::is_alnum(c) { key.push(if c >= 'A' && c <= 'Z' { c + 32 } else { c }); }
        else if key.len > 0 { key.push('-'); }
    }
    while key.len > 0 && key[key.len-1] == '-' { key.resize(key.len-1, 0); }
    if key.len == 0 { key.append("plugin"); }
    format(key, "-", digest8(identity)[..]);
    return key;
}

fn staging(folder: const u8[:]) -> u8[>..] {
    var id: u8[>..] = [];
    uuid::format(uuid::v4(), id);
    return config::join_path(folder, str(".stage-", id[..]));
}

struct PendingDir { offset: i64, depth: i64 }

// Never dereference a link, copy a device, or import the source's Git state.
fn copy_snapshot(src: const u8[:], dst: const u8[:]) -> bool {
    var jobs: PendingDir[>..] = [];
    var paths: u8[>..] = [];
    var files = 0;
    var total = 0;
    jobs.push(PendingDir { offset: 0, depth: 0 });
    while jobs.len > 0 {
        let job = jobs[jobs.len-1];
        jobs.resize(jobs.len - 1, job);
        let relative = str(paths[job.offset..]);
        paths.resize(job.offset, 0);
        let input = if relative.len == 0 { str(src) } else { config::join_path(src, relative) };
        let output = if relative.len == 0 { str(dst) } else { config::join_path(dst, relative) };
        if job.depth > 64 || stat_kind(input, false) != 2 || !make_dir(output) { return false; }
        var entries: dirscan::Entry[>..] = [];
        if !dirscan::read(input, entries) { return false; }
        for entry in entries {
            if entry.name[..] == ".git" || entry.kind == 3 { continue; }
            files++;
            if files > 50000 { return false; }
            if entry.kind == 2 {
                jobs.push(PendingDir { offset: paths.len, depth: job.depth+1 });
                if relative.len > 0 { paths.append(relative[..]); paths.push('/'); }
                paths.append(entry.name[..]);
                if paths.len > 16777216 { return false; }
            } else if entry.kind == 1 {
                let from = config::join_path(input, entry.name);
                let to = config::join_path(output, entry.name);
                var bytes: u8[>..] = [];
                if !store::read_bounded(from, 67108864, bytes) { return false; }
                total += bytes.len;
                let mode = stat_mode(from, false);
                if total > 536870912 || mode < 0 || !write_file(to, bytes) || !chmod(to, mode & 511) { return false; }
            }
        }
    }
    return true;
}

fn discover_one(folder: const u8[:], subdir: const u8[:], fallback: const u8[:], out: u8[>..]&) -> i64 {
    var raw: u8[>..] = [];
    var found = false;
    for relative in ["plugin.json", ".grok-plugin/plugin.json", ".claude-plugin/plugin.json"] {
        let file = config::join_path(folder, relative);
        if stat_kind(file, false) == 0 { continue; }
        if !store::read_bounded(file, 4194304, raw) { return -1; }
        found = true;
        break;
    }
    if !found {
        var components = false;
        for part in ["skills", "agents", "commands", "hooks/hooks.json", ".mcp.json", ".lsp.json"] {
            if stat_kind(config::join_path(folder, part), false) != 0 { components = true; break; }
        }
        if !components { return 0; }
        format(raw, "{\"name\":", value::quoted(fallback)[..], "}");
    }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, error = json::parse(raw, nodes, strings);
    let name = value::text(doc, "name");
    if error.len > 0 || !valid_name(name) || !string_field(doc, "version", true) ||
       !string_field(doc, "description", true) || !safe_subdir(subdir) { return -1; }
    if out.len > 1 { out.push(','); }
    json::format_key(out, name);
    out.push('{');
    let version, has_version = json::as_string(json::member(doc, "version"));
    if has_version { format(out, "\"version\":", value::quoted(version)[..]); }
    if subdir.len > 0 {
        if has_version { out.push(','); }
        format(out, "\"subdir\":", value::quoted(subdir)[..]);
    }
    out.push('}');
    return 1;
}

fn discover(folder: const u8[:], subdir: const u8[:], fallback: const u8[:], out: u8[>..]&) -> bool {
    if !safe_subdir(subdir) { return false; }
    let start = if subdir.len == 0 { str(folder) } else { config::join_path(folder, subdir) };
    if stat_kind(start, false) != 2 { return false; }
    out.push('{');
    let result = discover_one(start, subdir, fallback, out);
    if result < 0 { return false; }
    if result == 0 {
        var entries: dirscan::Entry[>..] = [];
        if !dirscan::read(start, entries) { return false; }
        sort(entries[..]) { a, b => compare(a.name, b.name) < 0 }
        for item in entries {
            if item.kind != 2 || starts_with(item.name, ".") { continue; }
            let child = config::join_path(start, item.name);
            let part = if subdir.len == 0 { str(item.name[..]) } else { str(subdir, "/", item.name[..]) };
            if discover_one(child, part, item.name, out) < 0 || out.len > MAX_REGISTRY { return false; }
        }
    }
    out.push('}');
    return out.len > 2;
}

// Only registered direct children are eligible for replacement or deletion.
fn destination(file: const u8[:], key: const u8[:], previous: json::Node?) -> u8[>..] {
    var folder: u8[>..] = [];
    if !safe_leaf(key) || !realpath(path::dir(file), folder) { return []; }
    let target = config::join_path(folder, key);
    if previous {
        if target[..] != value::text(previous, "path") || stat_kind(target, false) != 2 { return []; }
    } else if stat_kind(target, false) != 0 { return []; }
    return target;
}

fn has_plugin(item: json::Node?, name: const u8[:]) -> bool {
    if json::member(json::member(item, "plugins"), name) { return true; }
    return false;
}

fn valid_inventory(rows: const Repo[:], key: const u8[:], plugins: json::Node?, old: json::Node?) -> bool {
    guard plugins else { return false; }
    if !plugins.first { return false; }
    var names: u8[>..] = [];
    json::each(plugins) { plugin =>
        if listed(names, plugin.key) { return false; }
        names.append(plugin.key);
        names.push('\n');
        for repo in rows {
            if repo.key != key && has_plugin(repo.item, plugin.key) { return false; }
        }
        if old && !has_plugin(old, plugin.key) { return false; }
    }
    let before = json::member(old, "plugins");
    if before {
        json::each(before) { plugin =>
            if !listed(names, plugin.key) { return false; }
        }
    }
    return true;
}

fn change_trust(folder: const u8[:], old: json::Node?, plugins: json::Node?,
                before: u8[>..]&, after: u8[>..]&) -> bool {
    let file = config::join_path(store::product_home(), "trusted-plugins");
    if stat_kind(file, false) != 0 && !store::read_bounded(file, 1048576, before) { return false; }
    var remove: u8[>..] = [];
    var additions: u8[>..] = [];
    if old && !trust_paths(remove, folder, json::member(old, "plugins")) { return false; }
    if plugins && !trust_paths(additions, folder, plugins) { return false; }
    // An update may not silently re-grant trust revoked since installation.
    if old && plugins {
        for line in split(additions, '\n') {
            if line.len > 0 && (!listed(before, line) || !listed(remove, line)) { return false; }
        }
    }
    for line in split(before, '\n') {
        if line.len > 0 && !listed(remove, trim(line)) { format(after, line, "\n"); }
    }
    for line in split(additions, '\n') {
        if line.len > 0 && !listed(after, line) { format(after, line, "\n"); }
    }
    return after.len <= 1048576;
}

// Stage and validate a complete replacement before moving the old snapshot.
// Keep the old directory until publication of both user files succeeds.
fn publish_snapshot(file: const u8[:], rows: const Repo[:], key: const u8[:], old: json::Node?,
                    stage: const u8[:], replacement: const u8[:]) -> bool {
    let target = destination(file, key, old);
    if target.len == 0 { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let new, error = json::parse(if replacement.len > 0 { replacement } else { "null" }, nodes, strings);
    let plugins = json::member(new, "plugins");
    if error.len > 0 || (replacement.len > 0 && !valid_inventory(rows, key, plugins, old)) { return false; }
    let trust = config::join_path(store::product_home(), "trusted-plugins");
    var before: u8[>..] = [];
    var after: u8[>..] = [];
    if !change_trust(target, old, plugins, before, after) { return false; }
    let backup = staging(path::dir(target));
    if old && !rename_file(target, backup) { return false; }
    let placed = stage.len == 0 || rename_file(stage, target);
    let existed = stat_kind(trust, false) == 1;
    let changed = after[..] != before[..];
    let saved = placed && (!changed || store::write_private(trust, after));
    if !saved || !save_registry(file, rows, key, replacement) {
        if saved && changed {
            if existed { store::write_private(trust, before); }
            else { os::delete_file(trust); }
        }
        if placed && stage.len > 0 { rename_file(target, stage); }
        if old { rename_file(backup, target); }
        return false;
    }
    if old && !os::remove_dir_all(backup) { write_stderr("Unable to remove previous plugin snapshot.\n"); }
    return true;
}

fn snapshot(file: const u8[:], rows: const Repo[:], key: const u8[:], old: json::Node?,
                  source_path: const u8[:], subdir: const u8[:], market: json::Node? = null, expected: const u8[:] = "",
                  remote: bool = false, revision: const u8[:] = "") -> i32 {
    let target = destination(file, key, old);
    if target.len == 0 || !safe_subdir(subdir) || within(target, source_path) || within(source_path, path::dir(target)) {
        return cmdout::fail("Invalid plugin installation path");
    }
    let stage = staging(path::dir(target));
    if stat_kind(stage, false) != 0 { return cmdout::fail("Cannot prepare plugin directory"); }
    defer { if stat_kind(stage, false) == 2 { os::remove_dir_all(stage); } }
    var commit: u8[>..] = [];
    if remote {
        var src = plugingit::Source { .. };
        if !plugingit::parse(source_path, src) || src.url[..] != source_path ||
           (revision.len > 0 && !plugingit::valid_ref(revision)) ||
           !pluginmarket::allowed(store::product_home(), source_path, true) {
            return cmdout::fail("Invalid Git plugin source or source blocked by policy");
        }
        if plugingit::require_sha(store::product_home()) && !plugingit::pinned(revision) {
            return cmdout::fail("Marketplace policy requires a full commit SHA");
        }
        src.reference.append(revision);
        if !plugingit::fetch(src, stage, commit) { return cmdout::fail("Could not fetch or verify plugin revision"); }
    } else if !copy_snapshot(source_path, stage) { return cmdout::fail("Failed to copy the local plugin"); }
    var plugins: u8[>..] = [];
    let base = if remote && ends_with(source_path, ".git") { source_path[..source_path.len-4] } else { source_path };
    let leaf = if expected.len > 0 { expected } else if subdir.len == 0 { path::base(base) } else { path::base(subdir) };
    if !discover(stage, subdir, leaf, plugins) { return cmdout::fail("No valid plugins found in source"); }
    if expected.len > 0 {
        var nodes: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let items, error = json::parse(plugins, nodes, strings);
        let entry = json::member(items, expected);
        if error.len > 0 || !value::is_object(items) { return cmdout::fail("Invalid plugin manifest"); }
        guard items else { return 1; }
        guard entry else { return cmdout::fail("Plugin name does not match the catalog"); }
        if entry.next || entry.key != expected { return cmdout::fail("Unexpected marketplace plugin inventory"); }
        var count = 0;
        json::each(items) { plugin => count++; }
        if count != 1 { return cmdout::fail("Unexpected marketplace plugin inventory"); }
    }
    let now = projection::stamp();
    let created = if old { value::text(old, "installed_at") } else { now[..] };
    var wire = str("{\"path\":", value::quoted(target)[..], ",\"kind\":{");
    if remote {
        format(wire, "\"type\":\"Git\",\"url\":", value::quoted(source_path)[..], ",\"commit\":", value::quoted(commit)[..]);
        if revision.len > 0 { format(wire, ",\"git_ref\":", value::quoted(revision)[..]); }
    } else { format(wire, "\"type\":\"Local\",\"source_path\":", value::quoted(source_path)[..]); }
    if subdir.len > 0 { format(wire, ",\"subdir\":", value::quoted(subdir)[..]); }
    format(wire, "},\"plugins\":", plugins[..], ",\"installed_at\":", value::quoted(created)[..],
        ",\"updated_at\":", value::quoted(now)[..]);
    if market { wire.append(",\"marketplace\":"); value::write(wire, market); }
    wire.push('}');
    if !publish_snapshot(file, rows, key, old, stage, wire) {
        return cmdout::fail("Plugin installation failed. Check plugin names, trust and registry permissions.");
    }
    print(if old { "Updated plugin: " } else { "Installed plugin: " }, key);
    return 0;
}

fn install(file: const u8[:], rows: const Repo[:], src: const u8[:]) -> i32 {
    let base, part, _ = split_once(src, '#');
    var resolved: u8[>..] = [];
    if base.len == 0 || !safe_subdir(part) { return cmdout::fail("Invalid plugin source"); }
    var spec = plugingit::Source { .. };
    let remote = !realpath(base, resolved) || stat_kind(resolved, false) != 2;
    if remote {
        if !plugingit::parse(src, spec) { return cmdout::fail("Cannot locate plugin source"); }
        resolved = str(spec.url[..]);
    } else if !pluginmarket::allowed(store::product_home(), resolved, false) {
        return cmdout::fail("Plugin source blocked by marketplace policy");
    }
    for repo in rows {
        let kind = json::member(repo.item, "kind");
        if source(repo.item) == resolved[..] && value::text(kind, "subdir") == part {
            return cmdout::fail("Plugin already installed. Run 'aster plugin update' to refresh it.");
        }
    }
    let key = repo_key(resolved, part);
    return snapshot(file, rows, key, null, resolved, part, null, "", remote, spec.reference);
}

fn refresh(file: const u8[:], rows: const Repo[:], repo: Repo) -> i32 {
    let kind = json::member(repo.item, "kind");
    var path: u8[>..] = [];
    let src = source(repo.item);
    if value::text(kind, "type") == "Git" {
        return snapshot(file, rows, repo.key, repo.item, src, value::text(kind, "subdir"),
            json::member(repo.item, "marketplace"), "", true, value::text(kind, "git_ref"));
    }
    if !pluginmarket::allowed(store::product_home(), src, false) || !realpath(src, path) || src != path[..] {
        return cmdout::fail(str("Plugin source unavailable for ", repo.key));
    }
    return snapshot(file, rows, repo.key, repo.item, path, value::text(kind, "subdir"),
        json::member(repo.item, "marketplace"));
}

fn update(file: const u8[:], rows: const Repo[:], name: const u8[:]) -> i32 {
    if name.len > 0 {
        for repo in rows { if has_plugin(repo.item, name) { return refresh(file, rows, repo); } }
        return cmdout::fail(str("Plugin ", value::quoted(name)[..], " not found."));
    }
    var status: i32 = 0;
    for row in rows {
        // Each successful refresh publishes new versions, so never write the
        // original index a second time while updating multiple repositories.
        var wire: u8[>..] = [];
        var nodes: json::Node[>..] = [];
        var strings: u8[>..] = [];
        if !store::read_bounded(file, MAX_REGISTRY, wire) { return cmdout::fail("Cannot reload plugin registry"); }
        let doc, error = json::parse(wire, nodes, strings);
        var current: Repo[>..] = [];
        if error.len > 0 || !registry(doc, current) { return cmdout::fail("Invalid plugin registry"); }
        for repo in current {
            if repo.key == row.key && refresh(file, current, repo) != 0 { status = 1; }
        }
    }
    return status;
}

fn remove_data(home: const u8[:], folder: const u8[:], plugins: json::Node?) -> bool {
    let base = config::join_path(home, "plugin-data");
    if stat_kind(base, false) == 0 { return true; }
    let scope = config::join_path(base, if within(folder, home) { "user" } else { "config" });
    if stat_kind(base, false) != 2 { return false; }
    if stat_kind(scope, false) == 0 { return true; }
    if stat_kind(scope, false) != 2 { return false; }
    guard plugins else { return false; }
    json::each(plugins) { plugin =>
        let root = plugin_root(folder, plugin);
        if root.len == 0 || !valid_name(plugin.key) { return false; }
        let parent = config::join_path(scope, digest8(root));
        if stat_kind(parent, false) != 0 {
            if stat_kind(parent, false) != 2 { return false; }
            let child = config::join_path(parent, plugin.key);
            if stat_kind(child, false) != 0 && (stat_kind(child, false) != 2 || !os::remove_dir_all(child)) { return false; }
        }
    }
    return true;
}

fn uninstall(file: const u8[:], rows: const Repo[:], repo: Repo, confirmed: bool, keep: bool) -> i32 {
    let plugins = json::member(repo.item, "plugins");
    guard plugins else { return cmdout::fail("Invalid plugin registry"); }
    let first = plugins.first;
    if !confirmed && first && first.next {
        return cmdout::fail("Multiple plugins are installed from this repository. Use --confirm to uninstall all of them.");
    }
    if !publish_snapshot(file, rows, repo.key, repo.item, "", "") {
        return cmdout::fail("Failed to uninstall plugin. Check installed path and registry.");
    }
    if !keep && !remove_data(store::product_home(), value::text(repo.item, "path"), plugins) {
        return cmdout::fail("Plugin uninstalled, but its data could not be removed.");
    }
    print("Uninstalled plugin: ", repo.key);
    return 0;
}
