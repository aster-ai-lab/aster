// Catalog browsing is read-only. An install resolves one exact catalog
// entry and records the canonical source and selected plugin directory.
namespace plugincmd;
import std;
import crypto;
import os;
import path;
import json;
import aster_os;
import aster_json;
import aster_core.config_paths;
import aster_core.store_files;
import .plugin_install;
import .plugin_market;
import .plugin_config;
import .command_output;

fn catalog_manifest(folder: const u8[:], raw: u8[>..]&) -> bool {
    for prefix in [".grok-plugin", ".claude-plugin"] {
        let dir = config::join_path(folder, prefix);
        if stat_kind(dir, false) != 2 { continue; }
        for name in ["marketplace.json", "plugin.json"] {
            let file = config::join_path(dir, name);
            if stat_kind(file, false) != 0 { return store::read_bounded(file, 4194304, raw); }
        }
    }
    return false;
}

fn clean_label(text: const u8[:]) -> bool {
    if text.len == 0 || text.len > 256 || trim(text) != text { return false; }
    for c in text { if c < 32 || c == 127 { return false; } }
    return true;
}

fn local_part(spec: json::Node?) -> const u8[:] {
    let text, ok = json::as_string(spec);
    if ok { return text; }
    if value::text(spec, "type") == "local" || value::text(spec, "source") == "local" {
        return value::text(spec, "path");
    }
    return "";
}

fn catalog(folder: const u8[:], label: u8[>..]&, entries: u8[>..]&) -> bool {
    var raw: u8[>..] = [];
    if !catalog_manifest(folder, raw) { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, error = json::parse(raw, nodes, strings);
    let name = value::text(doc, "name");
    let items = json::member(doc, "plugins");
    if error.len > 0 || !clean_label(name) || !value::is_array(items) { return false; }
    label.append(name);
    guard items else { return false; }
    var names: u8[>..] = [];
    entries.push('[');
    json::each(items) { item =>
        let plugin = value::text(item, "name");
        let spec = json::member(item, "source");
        if !valid_name(plugin) || listed(names, plugin) || !string_field(item, "version", true) ||
           !string_field(item, "description", true) { return false; }
        names.append(plugin);
        names.push('\n');
        let relative = local_part(spec);
        let sub = if starts_with(relative, "./") { relative[2..] } else { relative };
        let url = value::text(spec, "url");
        if sub.len == 0 {
            if value::text(spec, "source") != "url" || !clean_label(url) { return false; }
        } else {
            if !safe_subdir(sub) || url.len != 0 { return false; }
            var full: u8[>..] = [];
            let target = config::join_path(folder, sub);
            if !realpath(target, full) || full[..] != target[..] || stat_kind(target, false) != 2 { return false; }
        }
        if entries.len > 1 { entries.push(','); }
        format(entries, "{\"name\":", value::quoted(plugin)[..], ",\"subdir\":", value::quoted(sub)[..],
            ",\"url\":", value::quoted(url)[..], ",\"sha\":", value::quoted(value::text(spec, "sha"))[..]);
        for key in ["version", "description"] {
            let text, present = json::as_string(json::member(item, key));
            if present { format(entries, ",\"", key, "\":", value::quoted(text)[..]); }
        }
        entries.push('}');
        if entries.len > MAX_REGISTRY { return false; }
    }
    entries.push(']');
    return true;
}

fn matches(spec: json::Node?, query: const u8[:]) -> bool {
    let url = pluginmarket::location(spec);
    if query == value::text(spec, "name") || query == url { return true; }
    if value::text(spec, "kind") == "git" {
        var git = plugingit::Source { .. };
        return plugingit::parse(query, git) && pluginmarket::identity(url)[..] == pluginmarket::identity(git.url)[..];
    }
    var path: u8[>..] = [];
    return realpath(query, path) && path[..] == url;
}

fn user_config(home: const u8[:], raw: u8[>..]&) -> bool {
    let file = config::join_path(home, "config.toml");
    return stat_kind(file, false) == 0 || store::read_bounded(file, pluginprefs::LIMIT, raw);
}

fn add_source(source: const u8[:], force: bool) -> i32 {
    let home = store::product_home();
    var url: u8[>..] = [];
    var name: u8[>..] = [];
    var entries: u8[>..] = [];
    var git = plugingit::Source { .. };
    let remote = !realpath(source, url) || stat_kind(url, false) != 2;
    if remote {
        if !plugingit::parse(source, git) || git.reference.len > 0 || git.subdir.len > 0 {
            return cmdout::fail("Invalid marketplace URL or missing directory");
        }
        url = str(git.url[..]);
    }
    if !pluginmarket::allowed(home, url, remote) { return cmdout::fail("Marketplace source blocked by policy"); }
    if !remote && !catalog(url, name, entries) { return cmdout::fail("Invalid marketplace manifest"); }
    name.clear();
    name.append(path::base(if remote && ends_with(url, ".git") { url[..url.len-4] } else { url[..] }));
    if !clean_label(name) { return cmdout::fail("Invalid marketplace name"); }
    let lock = pluginprefs::acquire(home);
    if lock == 0 { return cmdout::fail("Cannot lock user configuration"); }
    defer filelock::release(lock);
    let sources = pluginmarket::load(home);
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let items, error = json::parse(sources, nodes, strings);
    if error.len > 0 || !value::is_array(items) { return cmdout::fail("Invalid marketplace configuration"); }
    guard items else { return 1; }
    json::each(items) { item =>
        if value::text(item, "name") == name[..] || matches(item, url) {
            return cmdout::fail("Marketplace source already configured");
        }
    }
    var raw: u8[>..] = [];
    var updated: u8[>..] = [];
    if remote && !force && !plugingit::probe(url) {
        return cmdout::fail("Cannot reach Git marketplace. Use --force to skip the reachability check.");
    }
    if !user_config(home, raw) || !pluginprefs::add_market(raw, name, url, remote, updated) ||
       !pluginprefs::save_market(home, raw, updated) { return cmdout::fail("Failed to write marketplace configuration"); }
    print("Added marketplace: ", name[..]);
    return 0;
}

fn cache_path(item: json::Node?) -> u8[>..] {
    let url = pluginmarket::location(item);
    if value::text(item, "kind") != "git" { return str(url); }
    let branch = value::text(json::member(item, "source"), "branch");
    var hash: u8[>..] = [];
    crypto::sha256_hex(str(url, "\n", branch), hash);
    return config::join_path(config::join_path(store::product_home(), "marketplace-cache"), hash);
}

fn cached_revision(item: json::Node?) -> u8[>..] {
    var raw: u8[>..] = [];
    if value::text(item, "kind") != "git" ||
       !store::read_bounded(config::join_path(cache_path(item), "commit"), 64, raw) || !plugingit::pinned(raw) { return []; }
    return raw;
}

fn update_cache(item: json::Node?, cache: const u8[:]) -> bool {
    let url = pluginmarket::location(item);
    var src = plugingit::Source { .. };
    if !plugingit::parse(url, src) || src.url[..] != url { return false; }
    let branch = value::text(json::member(item, "source"), "branch");
    if branch.len > 0 && !plugingit::valid_ref(branch) { return false; }
    src.reference.append(branch);
    let parent = path::dir(cache);
    if !store::private_dir(parent) { return false; }
    let stage = staging(parent);
    if !make_dir(stage) { return false; }
    defer { if stat_kind(stage, false) == 2 { os::remove_dir_all(stage); } }
    let tree = config::join_path(stage, "files");
    var commit: u8[>..] = [];
    var name: u8[>..] = [];
    var entries: u8[>..] = [];
    if !plugingit::fetch(src, tree, commit) || !catalog(tree, name, entries) ||
       !store::write_private(config::join_path(stage, "commit"), commit) { return false; }
    let old = staging(parent);
    let exists = stat_kind(cache, false) != 0;
    if exists && (stat_kind(cache, false) != 2 || !rename_file(cache, old)) { return false; }
    if !rename_file(stage, cache) {
        if exists { rename_file(old, cache); }
        return false;
    }
    if exists { os::remove_dir_all(old); }
    return true;
}

fn catalog_folder(item: json::Node?) -> u8[>..] {
    let dir = cache_path(item);
    if value::text(item, "kind") == "git" { return config::join_path(dir, "files"); }
    return str(dir[..]);
}

fn read_catalog(item: json::Node?, entries: u8[>..]&, refresh: bool = false, install: bool = false) -> bool {
    let source = pluginmarket::location(item);
    let remote = value::text(item, "kind") == "git";
    if !pluginmarket::allowed(store::product_home(), source, remote) { return false; }
    if remote {
        let cache = cache_path(item);
        if !refresh && !install && stat_kind(cache, false) == 0 { entries.append("[]"); return true; }
        if (refresh || stat_kind(cache, false) == 0) && !update_cache(item, cache) { return false; }
        if cached_revision(item).len == 0 { return false; }
    }
    let folder = catalog_folder(item);
    var label: u8[>..] = [];
    var directory: u8[>..] = [];
    return realpath(folder, directory) && directory[..] == folder[..] && catalog(directory, label, entries);
}

fn sync_sources(query: const u8[:]) -> i32 {
    let sources = pluginmarket::load(store::product_home());
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let items, error = json::parse(sources, nodes, strings);
    if error.len > 0 || !value::is_array(items) { return cmdout::fail("Invalid marketplace configuration"); }
    guard items else { return 1; }
    var count = 0;
    var failed = 0;
    json::each(items) { item =>
        if query.len == 0 || matches(item, query) {
            var entries: u8[>..] = [];
            if !read_catalog(item, entries, true) { failed++; }
            count++;
        }
    }
    if failed > 0 { return cmdout::fail(str("Failed to refresh ", failed, " marketplace source(s)")); }
    if count == 0 && query.len > 0 { return cmdout::fail("Marketplace source not found"); }
    print("Updated ", count, " marketplace source(s)");
    return 0;
}

fn inventory(out: u8[>..]&, folder: const u8[:], sub: const u8[:], name: const u8[:]) {
    var skills = 0;
    var hooks = false;
    var agents = false;
    var mcp = false;
    if sub.len > 0 {
        let root = config::join_path(folder, sub);
        let directory = config::join_path(root, "skills");
        var entries: dirscan::Entry[>..] = [];
        if stat_kind(directory, false) == 2 && dirscan::read(directory, entries) {
            for entry in entries {
                if entry.kind == 2 && stat_kind(config::join_path(config::join_path(directory, entry.name),
                    "SKILL.md"), false) == 1 { skills++; }
            }
        }
        let agents_dir = config::join_path(root, "agents");
        entries.clear();
        agents = stat_kind(agents_dir, false) == 2 && dirscan::read(agents_dir, entries) && entries.len > 0;
        hooks = stat_kind(config::join_path(root, "hooks"), false) == 2 &&
            stat_kind(config::join_path(root, "hooks/hooks.json"), false) == 1;
        mcp = stat_kind(config::join_path(root, ".mcp.json"), false) == 1;
    }
    format(out, ",\"skill_count\":", skills, ",\"has_hooks\":", hooks, ",\"has_agents\":", agents, ",\"has_mcp\":", mcp);
    // The optional index enriches listings. It never authorizes installation.
    for dir in [".grok-plugin", ".claude-plugin"] {
        let parent = config::join_path(folder, dir);
        if stat_kind(parent, false) != 2 { continue; }
        let file = config::join_path(parent, "plugin-index.json");
        if stat_kind(file, false) == 0 { continue; }
        var raw: u8[>..] = [];
        if !store::read_bounded(file, 4194304, raw) { return; }
        var nodes: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let doc, error = json::parse(raw, nodes, strings);
        if error.len > 0 || value::number(doc, "version") != 1 { return; }
        let plugin = json::member(json::member(doc, "plugins"), name);
        let components = json::member(plugin, "components");
        if value::is_object(components) {
            out.append(",\"components\":");
            value::write(out, components);
        }
        return;
    }
}

fn offers(out: u8[>..]&, rows: const Repo[:], item: json::Node?, query: const u8[:]) -> bool {
    var catalog_data: u8[>..] = [];
    if !read_catalog(item, catalog_data, false, query.len > 0) { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let entries, error = json::parse(catalog_data, nodes, strings);
    if error.len > 0 || !value::is_array(entries) { return false; }
    guard entries else { return false; }
    json::each(entries) { entry =>
        let name = value::text(entry, "name");
        var present = false;
        for repo in rows {
            let market = json::member(repo.item, "marketplace");
            if value::text(market, "source_url_or_path") == pluginmarket::location(item) &&
               value::text(market, "plugin_subdir") == value::text(entry, "subdir") &&
               has_plugin(repo.item, name) { present = true; break; }
        }
        if (query.len == 0 && !present) || (query.len > 0 && name == query) {
            if out.len > 1 { out.push(','); }
            format(out, "{\"name\":", value::quoted(name)[..], ",\"marketplace\":", value::quoted(value::text(item, "name"))[..]);
            if query.len == 0 {
                out.append(",\"status\":\"available\"");
                inventory(out, catalog_folder(item), value::text(entry, "subdir"), name);
                for key in ["version", "description"] {
                    format(out, ",\"", key, "\":");
                    let text, found = json::as_string(json::member(entry, key));
                    if found { json::format_string(out, text); }
                    else { out.append("null"); }
                }
            } else {
                format(out, ",\"source\":", value::quoted(pluginmarket::location(item))[..],
                    ",\"commit\":", value::quoted(cached_revision(item))[..], ",\"entry\":");
                value::write(out, entry);
            }
            out.push('}');
            if out.len > MAX_REGISTRY { return false; }
        }
    }
    return true;
}

fn available(out: u8[>..]&, rows: const Repo[:], query: const u8[:] = "", qualifier: const u8[:] = "") -> bool {
    let sources = pluginmarket::load(store::product_home());
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let items, error = json::parse(sources, nodes, strings);
    if error.len > 0 || !value::is_array(items) { return false; }
    guard items else { return false; }
    json::each(items) { item =>
        if (qualifier.len == 0 || matches(item, qualifier)) && !offers(out, rows, item, query) { return false; }
    }
    return true;
}

fn from_catalog(file: const u8[:], rows: const Repo[:], src: const u8[:]) -> i32 {
    let name, qualifier, qualified = split_once(src, '@');
    if !valid_name(name) || (qualified && qualifier.len == 0) { return cmdout::fail("Invalid marketplace plugin name"); }
    var data = str("[");
    if !available(data, rows, name, qualifier) { return cmdout::fail("Unable to read marketplace sources"); }
    data.push(']');
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let items, error = json::parse(data, nodes, strings);
    if error.len > 0 || !value::is_array(items) { return cmdout::fail("Invalid catalog results"); }
    guard items else { return 1; }
    let offer = items.first;
    guard offer else { return cmdout::fail("No matching marketplace plugin found"); }
    if offer.next { return cmdout::fail("Multiple marketplaces offer this plugin. Specify name@marketplace."); }
    let location = value::text(offer, "source");
    let entry = json::member(offer, "entry");
    let sub = value::text(entry, "subdir");
    let provenance = str("{\"source_url_or_path\":", value::quoted(location)[..],
        ",\"source_display_name\":", value::quoted(value::text(offer, "marketplace"))[..],
        ",\"plugin_subdir\":", value::quoted(sub)[..], "}");
    var refs: json::Node[>..] = [];
    var labels: u8[>..] = [];
    let market, err = json::parse(provenance, refs, labels);
    if err.len > 0 { return cmdout::fail("Invalid marketplace source"); }
    let url = value::text(entry, "url");
    let sha = value::text(entry, "sha");
    let revision = value::text(offer, "commit");
    if sha.len > 0 && !plugingit::pinned(sha) { return cmdout::fail("Invalid marketplace commit SHA"); }
    if url.len > 0 {
        return snapshot(file, rows, repo_key(url, ""), null, url, "", market, name, true, sha);
    }
    if sub.len == 0 { return cmdout::fail("Invalid local marketplace source"); }
    if revision.len > 0 {
        if (sha.len > 0 && sha != revision) || (plugingit::require_sha(store::product_home()) && sha.len == 0) {
            return cmdout::fail("Marketplace plugin does not match a pinned commit");
        }
        return snapshot(file, rows, repo_key(location, sub), null, location, sub, market, name, true, revision);
    }
    let path = config::join_path(location, sub);
    return snapshot(file, rows, repo_key(location, sub), null, path, "", market, name);
}

fn uninstall_source(file: const u8[:], location: const u8[:]) -> bool {
    if stat_kind(file, false) == 0 { return true; }
    let lock = registry_lock(file);
    if lock == 0 { return false; }
    defer filelock::release(lock);
    loop {
        var raw: u8[>..] = [];
        var nodes: json::Node[>..] = [];
        var strings: u8[>..] = [];
        if !store::read_bounded(file, MAX_REGISTRY, raw) { return false; }
        let doc, error = json::parse(raw, nodes, strings);
        var rows: Repo[>..] = [];
        if error.len > 0 || !registry(doc, rows) { return false; }
        var removed = false;
        for repo in rows {
            let market = json::member(repo.item, "marketplace");
            if value::text(market, "source_url_or_path") == location {
                if uninstall(file, rows, repo, true, true) != 0 { return false; }
                removed = true;
                break;
            }
        }
        if !removed { return true; }
    }
}

fn drop_source(query: const u8[:]) -> i32 {
    let home = store::product_home();
    let lock = pluginprefs::acquire(home);
    if lock == 0 { return cmdout::fail("Cannot lock user configuration"); }
    defer filelock::release(lock);
    let sources = pluginmarket::load(home);
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let items, error = json::parse(sources, nodes, strings);
    if error.len > 0 || !value::is_array(items) { return cmdout::fail("Invalid marketplace configuration"); }
    guard items else { return 1; }
    var name: u8[>..] = [];
    var url: u8[>..] = [];
    json::each(items) { item =>
        if matches(item, query) {
            if name.len > 0 { return cmdout::fail("Ambiguous marketplace source"); }
            name.append(value::text(item, "name"));
            url.append(pluginmarket::location(item));
        }
    }
    if name.len == 0 { return cmdout::fail("Marketplace source not found"); }
    var raw: u8[>..] = [];
    var updated: u8[>..] = [];
    if !user_config(home, raw) || !pluginprefs::drop_market(raw, name, url, updated) {
        return cmdout::fail("Cannot remove a managed or invalid marketplace source");
    }
    let file = registry_path(home);
    if file.len == 0 || !uninstall_source(file, url) { return cmdout::fail("Cannot uninstall marketplace plugins"); }
    if !pluginprefs::save_market(home, raw, updated) { return cmdout::fail("Failed to save marketplace configuration"); }
    print("Removed marketplace: ", name[..]);
    return 0;
}
