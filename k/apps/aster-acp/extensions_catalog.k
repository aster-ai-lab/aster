// A catalog read does not execute hook bodies, contact a marketplace or
// grant trust. Show declared sources separately from admitted capabilities.
import std;
import os;
import path;
import json;
import toml;
import aster_os;
import aster_core;
import .resource_list;

fn hook_entry(rows: ResourceList&, event: const u8[:], origin: const u8[:], item: json::Node?) {
    let kind = value::text(item, "type");
    if kind != "command" && kind != "http" && kind != "prompt" && kind != "agent" { return; }
    let target = if kind == "command" { "command" } else if kind == "http" { "url" } else { "prompt" };
    if value::text(item, target).len == 0 { return; }
    let timeout = value::number(item, "timeout");
    var detail = str(origin, "  ", kind, "  configured, inactive");
    if timeout > 0 { format(detail, "  ", timeout, "s"); }
    resource_row(rows, event, detail);
}

fn hook_settings(raw: const u8[:], origin: const u8[:], rows: ResourceList&) {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, err = json::parse(raw, nodes, strings);
    let hooks = json::member(doc, "hooks");
    guard hooks else { return; }
    if err.len > 0 || !value::is_object(hooks) { return; }
    json::each(hooks) { event =>
        if value::is_array(event) && resource_key(event.key) {
            json::each(event) { group =>
                let actions = json::member(group, "hooks");
                if actions {
                    if value::is_array(actions) {
                        json::each(actions) { item => hook_entry(rows, event.key, origin, item); }
                    }
                } else { hook_entry(rows, event.key, origin, group); }
            }
        }
    }
}

fn configured_hooks(run: const agent::Run&, rows: ResourceList&) {
    let home = config::home();
    var remaining = 8388608;
    for index in 2 {
        let base = if index == 0 { home[..] } else { run.workspace[..] };
        let origin = if index == 0 { "user" } else { "project" };
        if index == 1 && base == home[..] { continue; }
        for item in [".aster/settings.json", ".claude/settings.json", ".claude/settings.local.json", ".cursor/hooks.json"] {
            var config_data: u8[>..] = [];
            if catalog_file(run, base, item, config_data) { hook_settings(config_data, str(origin, "  ", item), rows); }
        }
        var files: dirscan::Entry[>..] = [];
        if !catalog_directory(run, base, ".aster/hooks", files) { continue; }
        for file in files {
            if file.kind != 1 || !ends_with(file.name[..], ".json") || !plugin::segment(file.name) { continue; }
            let relative = str(".aster/hooks/", file.name[..]);
            var data: u8[>..] = [];
            if !catalog_file(run, base, relative, data) { continue; }
            remaining -= data.len;
            if remaining < 0 { rows.truncated = true; return; }
            hook_settings(data, str(origin, "  ", relative[..]), rows);
        }
    }
}

fn marketplace_index(name: const u8[:], raw: const u8[:], rows: ResourceList&) -> bool {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let index, err = json::parse(raw, nodes, strings);
    let items = json::member(index, "plugins");
    guard items else { return false; }
    if err.len > 0 || !value::is_array(items) { return false; }
    resource_row(rows, name, "local marketplace");
    json::each(items) { item =>
        let id = value::text(item, "name");
        if resource_key(id) {
            let detail = str(name, "  ", value::text(item, "version"), "  ", value::text(item, "description"));
            resource_row(rows, id, detail);
        }
        if rows.truncated { return true; }
    }
    return true;
}

fn marketplace_source(run: const agent::Run&, name: const u8[:], source: const u8[:], location: const u8[:],
                      seen: u8[>..]&, rows: ResourceList&) {
    if !resource_key(name) || rows.truncated { return; }
    let key = str("\n", name, "\n");
    if find(seen, key) >= 0 { return; }
    if seen.len > 4096 || rows.count >= 128 { rows.truncated = true; return; }
    seen.append(key[..]);
    if source == "git" || source == "github" {
        resource_row(rows, name, str(source, "  remote source, not fetched"));
        return;
    }
    if source != "local" || !config::clean(location) || location.len > 3800 { return; }
    var root = str(location);
    if starts_with(location, "~/") { root = config::join_path(config::home(), location[2..]); }
    if path::is_abs(root) && stat_kind(root, false) == 2 {
        for file in [".grok-plugin/marketplace.json", ".claude-plugin/marketplace.json",
                     ".grok-plugin/plugin.json", ".claude-plugin/plugin.json"] {
            var data: u8[>..] = [];
            if catalog_file(run, root, file, data) && marketplace_index(name, data, rows) { return; }
        }
    }
    resource_row(rows, name, "local index unavailable");
}

fn json_marketplaces(run: const agent::Run&, raw: const u8[:], seen: u8[>..]&, rows: ResourceList&) {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, err = json::parse(raw, nodes, strings);
    let markets = json::member(doc, "extraKnownMarketplaces");
    guard markets else { return; }
    if err.len > 0 || !value::is_object(markets) { return; }
    json::each(markets) { entry =>
        let spec = json::member(entry, "source");
        let source = value::text(spec, "source");
        let field = if source == "local" { "path" } else if source == "git" { "url" } else { "repo" };
        let location = value::text(spec, field);
        if location.len > 0 { marketplace_source(run, entry.key, source, location, seen, rows); }
    }
}

// The standard parser handles a table body. Split repeated source headers
// only in single-line TOML, where a quoted value cannot simulate a header.
fn toml_marketplaces(run: const agent::Run&, raw: const u8[:], seen: u8[>..]&, rows: ResourceList&) {
    if find(raw, "\"\"\"") >= 0 || find(raw, "'''") >= 0 { return; }
    var body: u8[>..] = [];
    var reading = false;
    let text = str(raw, "\n[end]");
    for line in split(text, '\n') {
        let s = trim(line);
        if !starts_with(s, "[") {
            if reading { format(body, line, "\n"); }
            continue;
        }
        if reading && body.len > 0 {
            var doc = toml::Doc { .. };
            var name: u8[>..] = [];
            var location: u8[>..] = [];
            if toml::parse(body, doc) && toml::get_str(doc, "name", name) {
                let local = toml::get_str(doc, "path", location);
                if (local && toml::find_entry(doc, "git") < 0) || (!local && toml::get_str(doc, "git", location)) {
                    if location.len > 0 { marketplace_source(run, name, if local { "local" } else { "git" }, location, seen, rows); }
                }
            }
        }
        reading = s == "[[marketplace.sources]]";
        body.clear();
    }
}

fn configured_marketplaces(run: const agent::Run&, rows: ResourceList&) {
    let home = config::home();
    var seen: u8[>..] = [];
    for file in [".aster/config.toml", ".aster/settings.json", ".claude/settings.json"] {
        var data: u8[>..] = [];
        if !catalog_file(run, home, file, data) { continue; }
        if ends_with(file, ".toml") { toml_marketplaces(run, data, seen, rows); }
        else { json_marketplaces(run, data, seen, rows); }
    }
}
