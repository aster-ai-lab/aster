namespace mcp_cli;
import std;
import .auth_cache;
import os;
import path;
import json;
import .options;
import .mcp_config;
import .mcp_doctor;
import .mcp_help;
import aster_core.config_paths;
import aster_core.store_files;
import aster_core.connector_values;
import aster_json;

root struct Request {
    action: u8[>..] = [],
    name: u8[>..] = [],
    source: u8[>..] = [],
    scope: u8[>..] = [],
    transport: u8[>..] = [],
    legacy: u8[>..] = [],
    kind: u8[>..] = [],
    machine: bool = false,
    pairs: connector::Pair[>..] = [],
    headers: bool = false,
    arguments: u8[>..] = [],
    rendered: u8[>..] = [],
}

fn problem(reason: const u8[:]) -> i32 {
    write_stderr(str(reason, "\n"));
    return 1;
}

fn run(start: i32, help: bool) -> i32 {
    var args = Request { .. };
    var index = start as i64;
    var global = cli::Global { .. };
    var literal = false;
    var usage = help;
    var legacy_args = false;
    while index < arg_count() {
        var word: u8[>..] = [];
        arg(index, word);
        index++;
        if !literal {
            if word[..] == "--" { literal = true; continue; }
            if word[..] == "--help" || word[..] == "-h" { return show_help(args.action[..], word[..] == "--help"); }
            if word[..] == "help" && args.action.len == 0 { usage = true; continue; }
            let status = cli::global_option(global, word, index, "aster mcp [OPTIONS] <COMMAND>", true);
            if status >= 0 {
                if status != 0 { return status; }
                continue;
            }
        }
        if args.action.len == 0 {
            if word[..] != "list" && word[..] != "add" && word[..] != "remove" && word[..] != "enable" &&
                word[..] != "disable" && word[..] != "doctor" { return cli::invalid(word); }
            args.action.append(word[..]);
            continue;
        }
        if !literal && starts_with(word[..], "-") {
            if (args.action[..] == "list" || args.action[..] == "doctor") && word[..] == "--json" && !args.machine {
                args.machine = true;
                continue;
            }
            let eq = find(word[..], "=");
            let flag = if eq > 0 { word[..eq] } else { word[..] };
            let scope = flag == "-s" || flag == "--scope";
            if args.action[..] != "add" && !(scope && args.action[..] == "remove") { return cli::invalid(flag); }
            var val: u8[>..] = [];
            if eq > 0 { val.append(word[eq+1..]); }
            else if index < arg_count() { arg(index, val); index++; }
            if val.len == 0 || (eq < 0 && starts_with(val[..], "-")) { return cli::missing(flag); }
            if scope && args.scope.len == 0 && (val[..] == "user" || val[..] == "project") { args.scope.append(val[..]); }
            else if (flag == "-t" || flag == "--transport") && args.transport.len == 0 &&
                (val[..] == "stdio" || val[..] == "http" || val[..] == "sse") { args.transport.append(val[..]); }
            else if flag == "-H" || flag == "--header" || flag == "-e" || flag == "--env" {
                let header = flag == "-H" || flag == "--header";
                let key, data, yes = split_once(val[..], if header { ':' } else { '=' });
                if !yes || (args.pairs.len > 0 && header != args.headers) ||
                    !connector::add_pair(args.pairs, if header { trim(key) } else { key }, if header { trim(data) } else { data }, header) {
                    return problem("Invalid MCP header or environment variable.");
                }
                args.headers = header;
            } else if (flag == "--command" || flag == "--url") && args.source.len == 0 {
                args.legacy.append(flag);
                args.source.append(val[..]);
            } else if flag == "--type" && args.kind.len == 0 { args.kind.append(val[..]); }
            else if flag == "--args" && !legacy_args {
                legacy_args = true;
                append_arg(args, val);
            } else { return cli::invalid(flag); }
            continue;
        }
        if args.name.len == 0 && args.action[..] != "list" {
            if !valid_name(word) { return problem(str("Invalid name '", word[..], "'. Names can only contain letters, numbers, hyphens, and underscores.")); }
            args.name.append(word[..]);
        } else if args.action[..] == "add" && args.source.len == 0 { args.source.append(word[..]); }
        else if args.action[..] == "add" && (args.legacy.len == 0 || legacy_args) { append_arg(args, word); }
        else { return cli::invalid(word); }
    }
    if usage { return show_help(args.action[..]); }
    if args.action.len == 0 { return show_help("", false, true); }
    if args.name.len == 0 && args.action[..] != "list" && args.action[..] != "doctor" { return cli::missing("<NAME>"); }
    if legacy_args && args.legacy[..] != "--command" { return cli::missing("--command"); }
    var section: u8[>..] = [];
    if args.action[..] == "add" {
        let result = build_section(args, section);
        if result != 0 { return result; }
    }
    account::startup();
    return execute(args, section);
}

fn append_arg(args: Request&, data: const u8[:]) {
    if args.arguments.len > 0 { args.arguments.append(", "); }
    json::format_string(args.arguments, data);
    format(args.rendered, " ", data);
}

fn build_section(args: Request&, section: u8[>..]&) -> i32 {
    if args.scope.len == 0 { args.scope.append("user"); }
    if args.kind.len > 0 && args.legacy[..] != "--url" { return problem("--type is only valid together with --url. Use --transport to choose the transport."); }
    if args.legacy[..] == "--url" && args.transport[..] == "stdio" { return problem("--url cannot be combined with --transport stdio. For a remote server, use --transport http or --transport sse."); }
    if args.transport.len == 0 {
        if args.legacy[..] == "--url" { args.transport.append(if args.kind[..] == "sse" || args.kind[..] == "SSE" { "sse" } else { "http" }); }
        else if args.legacy.len == 0 && args.arguments.len == 0 && (args.headers || args.pairs.len == 0) &&
            (starts_with(args.source[..], "http://") || starts_with(args.source[..], "https://")) {
            args.transport.append("http");
            write_stderr(str("No --transport given; '", args.source[..], "' starts with http(s)://, adding as an HTTP server. Use --transport sse for an SSE server, or --transport stdio to force a stdio command.\n"));
        } else { args.transport.append("stdio"); }
    }
    format(section, "[mcp_servers.", args.name[..], "]\n");
    if args.transport[..] == "stdio" {
        if args.source.len == 0 { return problem("A command is required for stdio servers. Usage: aster mcp add <name> -- <command> [args...]"); }
        if args.headers { return problem("--header can only be used with HTTP or SSE servers."); }
        let key, _, assignment = split_once(args.source[..], '=');
        if assignment && key.len > 0 && !ascii::is_digit(key[0]) {
            var identifier = true;
            for ch in key { if !ascii::is_alnum(ch) && ch != '_' { identifier = false; } }
            if identifier { return problem("Invalid command. Pass each environment variable as its own -e KEY=value flag."); }
        }
        format(section, "command = ", value::quoted(args.source[..])[..], "\nargs = [", args.arguments[..], "]\n");
    } else {
        if args.source.len == 0 { return problem(str("A URL is required for ", args.transport[..], " servers. Usage: aster mcp add --transport ", args.transport[..], " <name> <url>")); }
        if !connector::target(args.source[..]) { return problem(str("Invalid URL '", args.source[..], "'. Server URLs must start with http:// or https://.")); }
        if args.arguments.len != 0 { return problem(str("Unexpected arguments after the URL: '", args.rendered[1..], "'. HTTP and SSE servers take a single URL.")); }
        if args.pairs.len > 0 && !args.headers { return problem("--env can only be used with stdio servers."); }
        format(section, "url = ", value::quoted(args.source[..])[..], "\n");
        if args.transport[..] == "sse" { section.append("type = \"sse\"\n"); }
    }
    section.append("enabled = true\n");
    if args.pairs.len > 0 {
        format(section, "\n[mcp_servers.", args.name[..], if args.headers { ".headers]\n" } else { ".env]\n" });
        for pair in args.pairs { format(section, pair.key[..], " = ", value::quoted(pair.val)[..], "\n"); }
    }
    return 0;
}

fn execute(args: const Request&, section: const u8[:]) -> i32 {
    var work: u8[>..] = [];
    let home = store::product_home();
    if !cwd(work) || !path::is_abs(home) { return problem("Cannot determine working directory or Aster home."); }
    let user = config::join_path(home, "config.toml");
    let local = config::join_path(config::join_path(work, ".aster"), "config.toml");
    var items: Server[>..] = [];
    var disabled: u8[>..] = [];
    var raw: u8[>..] = [];
    let name = args.name[..];
    let action = args.action[..];
    let selected = if action == "doctor" { "" } else { name };
    if args.scope[..] == "project" && local[..] == user[..] { return problem("Project configuration is the user configuration."); }
    if args.scope[..] != "project" && (!read_config(user, raw) ||
        !decode(raw, user, "user", items, disabled, selected)) { return problem("Cannot load user MCP configuration."); }
    let user_count = items.len;
    var project: u8[>..] = [];
    var project_disabled: u8[>..] = [];
    if args.scope[..] != "user" && local[..] != user[..] && (!read_config(local, project) ||
        !decode(project, local, "project", items, project_disabled, selected)) { return problem("Cannot load project MCP configuration."); }
    if action == "list" { return list_servers(items, disabled, args.machine); }
    if !unmanaged(home) { return problem("Cannot check managed MCP policy."); }
    if action == "doctor" { return diagnose(work, user, user_count, items, disabled, name, args.machine); }
    let here = local[..] != user[..] && lookup(items, name, local) >= 0;
    let there = lookup(items, name, user) >= 0;
    var editing_project = args.scope[..] == "project";
    var setting: u8[>..] = [];
    let display = if env("ASTER_HOME", setting) && setting.len > 0 { "$ASTER_HOME/config.toml" }
        else if env("GROK_HOME", setting) && setting.len > 0 { "$GROK_HOME/config.toml" } else { "~/.aster/config.toml" };
    if action == "remove" {
        if args.scope.len == 0 && here && there {
            return problem(str("MCP server '", name, "' exists in multiple scopes:\n  user: ", display,
                "\n  project: ", local[..], "\nSpecify which one to remove, e.g.: aster mcp remove ", name, " --scope project"));
        }
        if args.scope.len == 0 { editing_project = here; }
        if (editing_project && !here) || (!editing_project && !there) {
            return problem(str("No MCP server named '", name, "' in ", if args.scope.len == 0 { "user or project" } else { args.scope[..] }, " config"));
        }
    } else if action != "add" {
        return set_enabled(name, action, items, disabled, raw, project, user, local, display);
    }
    let file = if editing_project { local[..] } else { user[..] };
    let scope = if editing_project { "project" } else { "user" };
    let before = if editing_project { project[..] } else { raw[..] };
    var out: u8[>..] = [];
    var verified: Server[>..] = [];
    var ignored: u8[>..] = [];
    if !rewrite(before, name, action, section, if editing_project { project_disabled[..] } else { disabled[..] }, out) ||
        !decode(out, file, scope, verified, ignored, name) || disabled_name(ignored, name) ||
        (action == "remove" && lookup(verified, name) >= 0) ||
        (action == "add" && lookup(verified, name) < 0) { return problem("Cannot update MCP configuration."); }
    if !store::private_dir(path::dir(file)) || !store::write_private(file, out) { return problem("Cannot write MCP configuration."); }
    if action == "remove" { print("Removed MCP server '", name, "' from ", scope, " config"); }
    else {
        let transport = if args.transport[..] == "stdio" { "stdio" } else if args.transport[..] == "http" { "HTTP" } else { "SSE" };
        print("Added ", transport, " MCP server '", name, "' with ", if transport == "stdio" { "command" } else { "URL" },
            ": ", args.source[..], args.rendered[..], " to ", scope, " config");
    }
    print("File modified: ", if editing_project { file } else { display });
    return 0;
}

fn set_enabled(name: const u8[:], action: const u8[:], items: const Server[:], disabled: const u8[:],
               raw: const u8[:], project: const u8[:], user: const u8[:], local: const u8[:], display: const u8[:]) -> i32 {
    let personal = disabled_name(disabled, name);
    let chosen = lookup(items, name);
    if chosen < 0 && !personal { return problem(str("No MCP server named '", name, "'.")); }
    let off = action == "disable";
    var sticky = false;
    var current = personal;
    var user_off = false;
    for entry, i in items {
        if entry.declaration.host { user_off = !entry.declaration.enabled; }
        if chosen == i && !entry.declaration.enabled {
            current = true;
            sticky = !entry.declaration.host;
        }
    }
    if current == off { print("MCP server '", name, "' is already ", action, "d."); return 0; }
    // A personal disable never modifies shared declarations. On enable,
    // validate both outputs before clearing a sticky project field.
    let change_user = off || personal || user_off;
    var out: u8[>..] = [];
    var shared: u8[>..] = [];
    var verified: Server[>..] = [];
    var names: u8[>..] = [];
    var ignored: u8[>..] = [];
    if change_user && (!rewrite(raw, name, action, "", disabled, out) ||
        !decode(out, user, "user", verified, names, name) || disabled_name(names, name) != off) {
        return problem("Cannot update user MCP configuration.");
    }
    if sticky && (!rewrite(project, name, "unstick", "", "", shared) ||
        !decode(shared, local, "project", verified, ignored, name) || lookup(verified, name, local) < 0) {
        return problem("Cannot update project MCP configuration.");
    }
    for entry in verified {
        if !off && !entry.declaration.enabled { return problem("MCP server is still disabled."); }
    }
    if change_user && (!store::private_dir(path::dir(user)) || !store::write_private(user, out)) {
        return problem("Cannot write user MCP configuration.");
    }
    if sticky && !store::write_private(local, shared) {
        if change_user && !store::write_private(user, raw) { return problem("Cannot restore user MCP configuration after failed project update."); }
        return problem("Cannot write project MCP configuration.");
    }
    print(if off { "Disabled" } else { "Enabled" }, " MCP server '", name, "'.");
    if change_user { print("File modified: ", display); }
    if sticky { print("File modified: ", local); }
    return 0;
}

fn unmanaged(home: const u8[:]) -> bool {
    var setting: u8[>..] = [];
    if env("GROK_CONFIG", setting) || env("GROK_CONFIG_PATH", setting) ||
        (env("GROK_MANAGED_CONFIG", setting) && setting[..] != "0") { return false; }
    for name in ["managed_config.toml", "requirements.toml", "managed_config_cache.json",
                 "managed_config.sig.json", "managed_identity.sig.json"] {
        if stat_kind(config::join_path(home, name), false) != 0 { return false; }
    }
    var host: u8[>..] = [];
    return host_os(host) && (host[..] == "windows" || (stat_kind("/etc/grok/managed_config.toml", false) == 0 &&
        stat_kind("/etc/grok/requirements.toml", false) == 0));
}

fn list_servers(items: const Server[:], disabled: const u8[:], machine: bool) -> i32 {
    var out = str("[");
    if !machine && items.len == 0 { print("No MCP servers configured. Run `aster mcp add --help` to get started."); }
    for entry, i in items {
        let name = entry.declaration.name;
        if lookup(items, name) != i { continue; }
        let enabled = entry.declaration.enabled && !disabled_name(disabled, name);
        if machine {
            if out.len > 1 { out.push(','); }
            format(out, entry.listing, ",\"enabled\":", if enabled { "true" } else { "false" },
                ",\"name\":", value::quoted(name)[..], ",\"scope\":\"", entry.scope, "\"}");
        } else {
            let suffix = if entry.scope == "project" {
                if enabled { " (project)" } else { " (disabled, project)" }
            } else if enabled { "" } else { " (disabled)" };
            print("  ", name, ": ", entry.target, suffix);
        }
    }
    if machine { out.push(']'); print_json(out); }
    return 0;
}
