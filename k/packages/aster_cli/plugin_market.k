namespace pluginmarket;
import std;
import os;
import json;
import toml;
import aster_json;
import aster_core.config_paths;
import aster_core.store_files;
import .plugin_config;
import .plugin_git;

root struct Sources {
    wire: u8[>..] = [],
    urls: u8[>..] = [],
}

fn append(items: Sources&, name: const u8[:], location: const u8[:], git: bool,
          branch: const u8[:], explicit: bool) {
    if name.len == 0 || location.len == 0 || contains(location, 0) { return; }
    if git {
        if !explicit {
            for existing in split(items.urls, 0) { if existing == location { return; } }
        }
        items.urls.append(location);
        items.urls.push(0);
    }
    if items.wire.len > 1 { items.wire.push(','); }
    format(items.wire, "{\"name\":", value::quoted(name)[..]);
    if git {
        format(items.wire, ",\"kind\":\"git\",\"source\":{\"url\":", value::quoted(location)[..], ",\"branch\":");
        if branch.len == 0 { items.wire.append("null"); }
        else { json::format_string(items.wire, branch); }
    } else {
        items.wire.append(",\"kind\":\"local\",\"source\":{\"path\":");
        if location[0] == '~' {
            let rest = if starts_with(location, "~/") { location[2..] } else { location[1..] };
            json::format_string(items.wire, config::join_path(config::home(), rest));
        } else { json::format_string(items.wire, location); }
    }
    items.wire.append("}}");
}

fn configured(items: Sources&, raw: const u8[:]) -> bool {
    var doc = toml::Doc { .. };
    let count = pluginprefs::parse(raw, doc);
    if count <= 0 { return false; }
    for i in count {
        let prefix = str("marketplace.sources.", i, ".");
        var name: u8[>..] = [];
        var location: u8[>..] = [];
        var branch: u8[>..] = [];
        if !toml::get_str(doc, str(prefix[..], "name"), name) { continue; }
        let git = toml::get_str(doc, str(prefix[..], "git"), location);
        if !git && !toml::get_str(doc, str(prefix[..], "path"), location) { continue; }
        toml::get_str(doc, str(prefix[..], "branch"), branch);
        append(items, name, location, git, branch, true);
    }
    return true;
}

fn settings(items: Sources&, raw: const u8[:], known: bool) {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, error = json::parse(raw, nodes, strings);
    if error.len > 0 { return; }
    let sources = if known { doc } else { json::member(doc, "extraKnownMarketplaces") };
    guard sources else { return; }
    if !value::is_object(sources) { return; }
    json::each(sources) { row =>
        let spec = json::member(row, "source");
        let kind = value::text(spec, "source");
        if kind == "local" { append(items, row.key, value::text(spec, "path"), false, "", false); }
        else if kind == "git" { append(items, row.key, value::text(spec, "url"), true, "", false); }
        else if kind == "github" {
            let repo = value::text(spec, "repo");
            if repo.len > 0 { append(items, row.key, str("https://github.com/", repo, ".git"), true, "", false); }
        }
    }
}

fn load(home: const u8[:]) -> u8[>..] {
    var items = Sources { .. };
    items.wire.push('[');
    for file in ["requirements.toml", "config.toml", "managed_config.toml"] {
        var raw: u8[>..] = [];
        if store::read_bounded(config::join_path(home, file), pluginprefs::LIMIT, raw) && configured(items, raw) { break; }
    }
    let user = config::home();
    for folder in [".aster", ".claude"] {
        let dir = config::join_path(user, folder);
        for file in ["settings.local.json", "settings.json", "plugins/known_marketplaces.json"] {
            var raw: u8[>..] = [];
            if store::read_bounded(config::join_path(dir, file), pluginprefs::LIMIT, raw) {
                settings(items, raw, file == "plugins/known_marketplaces.json");
            }
        }
    }
    items.wire.push(']');
    return str(items.wire[..]);
}

fn location(source: json::Node?) -> const u8[:] {
    return value::text(json::member(source, "source"), if value::text(source, "kind") == "git" { "url" } else { "path" });
}

// Compare only the scheme and host case-insensitively. Path case is significant.
fn identity(url: const u8[:]) -> u8[>..] {
    let input = if ends_with(url, ".git") { url[..url.len-4] } else { url };
    var out = str(input);
    let protocol = find(input, "://");
    let start = if protocol < 0 { 0 } else { protocol + 3 };
    let end = find(input[start..], if protocol < 0 { ":" } else { "/" });
    if end > 0 { to_lower(out[..start+end]); }
    return out;
}

fn listed(doc: toml::Doc&, key: const u8[:], url: const u8[:], remote: bool) -> bool {
    if toml::has(doc, key) { return false; }
    let prefix = str(key, ".");
    var active = false;
    for item in doc.entries {
        let name = doc.key_buf[item.key_start..item.key_start + item.key_len];
        if starts_with(name, prefix) { active = true; break; }
    }
    if !active { return true; }
    if !remote { return false; }
    let target = identity(url);
    for i in doc.entries.len {
        let group = str(prefix[..], i, ".");
        var kind: u8[>..] = [];
        var location: u8[>..] = [];
        if !toml::get_str(doc, str(group[..], "source"), kind) { continue; }
        if kind[..] == "github" && toml::get_str(doc, str(group[..], "repo"), location) {
            var src = plugingit::Source { .. };
            if plugingit::parse(location, src) && starts_with(src.url, "https://github.com/") &&
               identity(src.url)[..] == target[..] { return true; }
        } else if kind[..] == "git" && toml::get_str(doc, str(group[..], "url"), location) &&
                  identity(location)[..] == target[..] { return true; }
    }
    return false;
}

fn allowed(home: const u8[:], url: const u8[:], remote: bool) -> bool {
    if url.len == 0 || contains(url, 0) { return false; }
    for root in [home, "/etc/aster", "/etc/grok"] {
        for name in ["requirements.toml", "managed_config.toml", "config.toml"] {
            if root != home && name == "config.toml" { continue; }
            let file = config::join_path(root, name);
            if stat_kind(file, false) == 0 { continue; }
            var raw: u8[>..] = [];
            var doc = toml::Doc { .. };
            if !store::read_bounded(file, pluginprefs::LIMIT, raw) || pluginprefs::parse(raw, doc) < 0 ||
               !listed(doc, "strict_known_marketplaces", url, remote) ||
               !listed(doc, "strictKnownMarketplaces", url, remote) { return false; }
        }
    }
    return true;
}
