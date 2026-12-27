// Installed plugins and marketplace metadata are read locally. Never load
// plugin code to display a manifest or inspect the registry.
namespace plugincmd;
import std;
import .plugin_catalog;
import .options;
import os;
import path;
import json;
import aster_os;
import aster_json;
import aster_core.config_paths;
import aster_core.store_files;
import .command_args;
import .command_output;
import .plugin_config;
import .plugin_market;

fn nullable(out: u8[>..]&, item: json::Node?, name: const u8[:]) {
    let text, ok = json::as_string(json::member(item, name));
    if ok { json::format_string(out, text); }
    else { out.append("null"); }
}

fn label(repo: json::Node?) -> u8[>..] {
    return str(if value::text(json::member(repo, "kind"), "type") == "Git" { "git: " } else { "local: " }, source(repo));
}

fn installed(out: u8[>..]&, rows: const Repo[:], machine: bool) {
    if rows.len == 0 && !machine {
        out.append("No plugins installed. Run `aster plugin install --help` to get started.\n");
    }
    for repo in rows {
        let plugins = json::member(repo.item, "plugins");
        let market = json::member(repo.item, "marketplace");
        guard plugins else { continue; }
        if !machine { format(out, "  ", repo.key, ": "); }
        var first = true;
        json::each(plugins) { plugin =>
            if machine {
                if out.len > 1 { out.push(','); }
                format(out, "{\"status\":\"installed\",\"name\":", value::quoted(plugin.key)[..],
                    ",\"repo_key\":", value::quoted(repo.key)[..], ",\"version\":");
                nullable(out, plugin, "version");
                format(out, ",\"path\":", value::quoted(value::text(repo.item, "path"))[..],
                    ",\"source\":", value::quoted(source(repo.item))[..], ",\"marketplace\":");
                nullable(out, market, "source_display_name");
                out.push('}');
            } else {
                if !first { out.append(", "); }
                out.append(plugin.key);
                first = false;
            }
        }
        if !machine {
            format(out, " [", label(repo.item)[..], "]");
            if value::is_object(market) { format(out, " (", value::text(market, "source_display_name"), ")"); }
            out.push('\n');
        }
    }
}

fn emit(out: u8[>..]&, machine: bool) -> i32 {
    if !machine { return cmdout::write(out); }
    out.push(']');
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let result, error = json::parse(out, nodes, strings);
    if error.len > 0 { return cmdout::fail("Invalid plugin result"); }
    return cmdout::machine(result);
}

fn run(start: i32) -> i32 {
    var args = cmdargs::Args { .. };
    let status = cmdargs::parse(args, "plugin", start);
    if status >= 0 { return status; }
    let cmd = grammar::COMMANDS[args.command];
    let machine = cmdargs::has(args, "json");
    if cmd.path == "aster plugin marketplace list" { return marketplaces(machine); }
    if cmd.path == "aster plugin marketplace add" { return add_source(cmdargs::get(args, "url"), cmdargs::has(args, "force")); }
    if cmd.path == "aster plugin marketplace remove" { return drop_source(cmdargs::get(args, "source")); }
    if cmd.path == "aster plugin marketplace update" { return sync_sources(cmdargs::get(args, "name")); }
    if cmd.name == "tag" {
        return plugingit::tag(cmdargs::get(args, "path", "."), cmdargs::has(args, "push"),
            cmdargs::has(args, "force"), cmdargs::has(args, "dry_run"));
    }
    if cmd.name == "validate" {
        var summary: u8[>..] = [];
        return manifest(summary, cmdargs::get(args, "path", "."), true);
    }
    let home = store::product_home();
    let file = registry_path(home);
    let name = cmdargs::get(args, "name");
    let src = cmdargs::get(args, "source");
    if cmd.name == "install" && !cmdargs::has(args, "trust") {
        return cmdout::fail(str("Source: ", value::quoted(src)[..],
            "\nInstalling activates plugin hooks, MCP servers and skills. Only proceed with --trust if you trust this source."));
    }
    if cmdargs::has(args, "available") && !machine {
        return cli::argument_error("the following required arguments were not provided:\n  --json", "aster plugin list --json --available");
    }
    let writing = cmd.name == "install" || cmd.name == "uninstall" || cmd.name == "update";
    if file.len == 0 { return cmdout::fail("Invalid plugin configuration"); }
    let lock = if writing { registry_lock(file) } else { 0 as u64 };
    if writing && lock == 0 { return cmdout::fail("Could not lock plugin registry"); }
    defer { if lock != 0 { filelock::release(lock); } }
    var raw: u8[>..] = [];
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    var rows: Repo[>..] = [];
    if stat_kind(file, false) != 0 {
        if !store::read_bounded(file, MAX_REGISTRY, raw) { return cmdout::fail("Cannot read plugin registry"); }
        let index, error = json::parse(raw, nodes, strings);
        if error.len > 0 || !registry(index, rows) { return cmdout::fail("Invalid plugin registry"); }
    }
    if cmd.name == "install" {
        let label, _, qualified = split_once(src, '@');
        if valid_name(src) || (qualified && valid_name(label) && !starts_with(src, "git@")) {
            return from_catalog(file, rows, src);
        }
        return install(file, rows, src);
    }
    if cmd.path == "aster plugin update" { return update(file, rows, name); }
    if cmd.path == "aster plugin list" {
        var out: u8[>..] = [];
        if machine { out.push('['); }
        installed(out, rows, machine);
        if cmdargs::has(args, "available") && !available(out, rows) { return cmdout::fail("Failed to load marketplace catalog"); }
        return emit(out, machine);
    }
    if cmd.name == "details" || cmd.name == "enable" || cmd.name == "disable" || cmd.name == "uninstall" {
        for repo in rows {
            if json::member(json::member(repo.item, "plugins"), name) {
                if cmd.name == "details" { return details(repo); }
                if cmd.name == "enable" || cmd.name == "disable" {
                    let enable = cmd.name == "enable";
                    if !pluginprefs::set(store::product_home(), name, enable) {
                        return cmdout::fail(str("Failed to ", cmd.name, " plugin: could not update config.toml"));
                    }
                    print(if enable { "Enabled plugin: " } else { "Disabled plugin: " }, name);
                    return 0;
                }
                return uninstall(file, rows, repo, cmdargs::has(args, "confirm"), cmdargs::has(args, "keep_data"));
            }
        }
        return cmdout::fail(str("Plugin \"", name, "\" not found.\nRun `aster plugin list` to see installed plugins."));
    }
    return cmdout::fail(str("Unsupported plugin operation: ", cmd.path));
}

fn component_path(root: const u8[:], relative: const u8[:], file: bool) -> bool {
    if contains(relative, 0) || relative.len > 4096 { return false; }
    let full = if path::is_abs(relative) { str(relative) } else { config::join_path(root, relative) };
    if file && stat_kind(full, true) != 1 { return false; }
    var base: u8[>..] = [];
    var resolved: u8[>..] = [];
    if !realpath(root, base) { return false; }
    if !realpath(full, resolved) { resolved = str(full[..]); }
    return resolved[..] == base[..] || (resolved.len > base.len && starts_with(resolved, base) &&
        (resolved[base.len] == '/' || resolved[base.len] == '\\'));
}

fn directories(root: const u8[:], doc: json::Node?, key: const u8[:]) -> i64 {
    let attr = json::member(doc, key);
    let one, single = json::as_string(attr);
    if single { return if component_path(root, one, false) { 1 } else { 0 }; }
    if attr && value::is_array(attr) {
        var count = 0;
        json::each(attr) { entry =>
            let item, ok = json::as_string(entry);
            if ok && component_path(root, item, false) { count++; }
        }
        return count;
    }
    return if stat_kind(config::join_path(root, key), true) == 2 { 1 } else { 0 };
}

fn configured(root: const u8[:], doc: json::Node?, key: const u8[:], file: const u8[:]) -> bool {
    let attr = json::member(doc, key);
    let location, specified = json::as_string(attr);
    if specified { return component_path(root, location, true); }
    return value::is_object(attr) || value::is_array(attr) || stat_kind(config::join_path(root, file), true) == 1;
}

fn describe(out: u8[>..]&, root: const u8[:], doc: json::Node?, validate: bool) {
    if validate {
        format(out, "Plugin manifest is valid.\n  name: ", value::text(doc, "name"), "\n");
        let version, present = json::as_string(json::member(doc, "version"));
        if present { format(out, "  version: ", version, "\n"); }
    }
    let description, present = json::as_string(json::member(doc, "description"));
    if present { format(out, "  description: ", description, "\n"); }
    format(out, "  components: ", directories(root, doc, "skills"), " skill dir(s), ",
        directories(root, doc, "commands"), " command dir(s), ", directories(root, doc, "agents"), " agent dir(s)");
    if configured(root, doc, "hooks", "hooks/hooks.json") { out.append(", hooks"); }
    if configured(root, doc, "mcpServers", ".mcp.json") { out.append(", MCP servers"); }
    if configured(root, doc, "lspServers", ".lsp.json") { out.append(", LSP servers"); }
    out.push('\n');
}

fn parse_failure(out: u8[>..]&, raw: const u8[:], path: const u8[:], reason: const u8[:]) {
    var line = 1;
    var column = 0;
    for c in raw {
        if c == '\n' { line++; column = 0; }
        else { column++; }
    }
    format(out, "failed to parse ", path, ": ", reason, " at line ", line, " column ", column);
}

fn manifest(out: u8[>..]&, root: const u8[:], validate: bool) -> i32 {
    if validate && stat_kind(root, true) != 2 { return cmdout::fail(str("Not a directory: ", root)); }
    for path in ["plugin.json", ".grok-plugin/plugin.json", ".claude-plugin/plugin.json"] {
        let file = config::join_path(root, path);
        var platform: u8[>..] = [];
        let display = if root == "." {
            str(if host_os(platform) && platform[..] == "windows" { ".\\" } else { "./" }, path)
        } else { str(file[..]) };
        if stat_kind(file, false) == 0 { continue; }
        var raw: u8[>..] = [];
        var failure: u8[>..] = [];
        if !component_path(root, path, true) || !store::read_bounded(file, 4194304, raw) { format(failure, "failed to read ", file[..]); }
        else {
            var nodes: json::Node[>..] = [];
            var strings: u8[>..] = [];
            let doc, error = json::parse(raw, nodes, strings);
            let name = value::text(doc, "name");
            if error.len > 0 {
                let reason = if trim(raw).len == 0 || ends_with(trim(raw), ":") { "EOF while parsing a value" } else { error };
                parse_failure(failure, raw, display, reason);
            } else if !json::member(doc, "name") {
                parse_failure(failure, raw, display, "missing field `name`");
            } else if !valid_name(name) {
                format(failure, "invalid plugin name ", value::quoted(name)[..],
                    ": must be 1-64 chars, lowercase alphanumeric + hyphens, no leading/trailing hyphens");
            } else if !string_field(doc, "version", true) || !string_field(doc, "description", true) {
                parse_failure(failure, raw, display, "expected a string");
            } else { describe(out, root, doc, validate); }
        }
        if validate && failure.len > 0 { return cmdout::fail(str("Failed to load manifest: ", failure[..])); }
        return cmdout::write(out);
    }
    if validate {
        out.append("No plugin.json found. Aster Code discovers skills, agents, and hooks automatically from standard directories. A manifest is only needed for custom paths or metadata.\n");
    }
    return cmdout::write(out);
}

fn details(repo: Repo) -> i32 {
    let root = value::text(repo.item, "path");
    var out = str(repo.key, "\n  path: ", root, "\n  kind: ", label(repo.item)[..]);
    let market = json::member(repo.item, "marketplace");
    if value::is_object(market) { format(out, "\n  source: ", value::text(market, "source_display_name")); }
    format(out, "\n  installed: ", value::text(repo.item, "installed_at"), "\n  updated: ", value::text(repo.item, "updated_at"));
    let plugins = json::member(repo.item, "plugins");
    guard plugins else { return cmdout::fail("Invalid plugin registry"); }
    var count = 0;
    json::each(plugins) { entry => count++; }
    format(out, "\n  plugins (", count, "):\n");
    json::each(plugins) { entry =>
        let version, has_version = json::as_string(json::member(entry, "version"));
        let subdir, has_subdir = json::as_string(json::member(entry, "subdir"));
        format(out, "    ", entry.key);
        if has_version { format(out, " v", version); }
        if has_subdir { format(out, " (subdir: ", subdir, ")"); }
        out.push('\n');
    }
    return manifest(out, root, false);
}

fn marketplaces(machine: bool) -> i32 {
    let raw = pluginmarket::load(store::product_home());
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let items, error = json::parse(raw, nodes, strings);
    if error.len > 0 || !value::is_array(items) { return cmdout::fail("Invalid marketplace sources"); }
    if machine { return cmdout::machine(items); }
    var out: u8[>..] = [];
    guard items else { return 1; }
    if !items.first {
        out.append("No marketplace sources configured.\nRun `aster plugin marketplace add --help` to get started.\n");
    } else {
        json::each(items) { item => format(out, "  ", value::text(item, "name"), ": ", pluginmarket::location(item), "\n"); }
    }
    return cmdout::write(out);
}
