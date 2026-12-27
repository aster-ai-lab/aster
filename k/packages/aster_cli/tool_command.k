// Local tool queries never fetch, publish shims, or change current versions.
namespace toolcmd;
import std;
import os;
import text.unicode;
import aster_os;
import aster_json;
import aster_core.config_paths;
import .command_args;
import .command_help;
import .command_output;
import .env_command;
import .env_runtime;
import .env_sources;
import .tool_store;
import .tool_metadata;
import .tool_shims;
import .tool_lock;
import .options;
import .tool_remove;
import .tool_prune;
import .tool_upgrade;

fn run(start: i32, identity: const u8[:]) -> i32 {
    var args = cmdargs::Args { .. };
    let parsed = cmdargs::parse(args, "tool", start);
    if parsed >= 0 { return parsed; }
    let valid = validate(args);
    if valid != 0 { return valid; }
    let action = grammar::COMMANDS[args.command].name;
    let machine = cmdargs::has(args, "json");
    var ctx = envrun::Context { .. };
    var doc = envcommand::Declarations { .. };
    let home = if action == "shim-exec" { cmdargs::get(args, "home") } else { "" };
    if !envrun::open(ctx, doc, action != "ls" && action != "ls-remote" && action != "uninstall" && action != "prune", home) { return 1; }
    ctx.identity.append(identity);
    ctx.offline = cmdargs::has(args, "offline");
    if action == "upgrade" { return toolupgrade::run(ctx, doc, args, machine); }
    if action == "prune" { return toolprune::run(ctx, args, machine); }
    if action == "uninstall" { return toolremove::run(ctx, args, machine); }
    if action == "lock" { return toollock::capture(ctx.store, ctx.project, identity, doc, machine); }
    if action == "ls-remote" {
        let name = cmdargs::get(args, "tool");
        if !ctx.offline && !toolmeta::refresh(ctx.store, name) { return 1; }
        return toolstore::remote(ctx.store, name, machine);
    }
    if action == "ls" {
        let lock = envsources::lock(ctx.store);
        if lock == 0 { return 1; }
        defer filelock::release(lock);
        return toolstore::list(ctx.store, machine);
    }
    let name = cmdargs::get(args, "tool");
    if action == "reshim" {
        if ctx.windows { return cmdout::fail("project dispatch shims are not supported on this platform"); }
        let count = toolshims::rebuild(ctx.home, ctx.store);
        if count < 0 { return cmdout::fail("rebuild command shims"); }
        return cmdout::write(str("Rebuilt ", count, " command shims.\n"));
    }
    if action == "shim-exec" {
        for item in doc.entries {
            if item.tool && !item.removed && doc.data[item.name.start..item.name.end] == name {
                return envrun::launch(ctx, doc, args);
            }
        }
        return cmdout::fail(str("no version is configured for shim command ", name));
    }
    if action == "install" || action == "use" { return install(ctx, doc, args, action == "use", machine); }
    if action == "which" { return which(ctx, doc, name, machine); }
    return cmdout::fail(str("unsupported tool command: ", action));
}

fn validate(args: const cmdargs::Args&) -> i32 {
    let cmd = grammar::COMMANDS[args.command];
    let tool = cmdargs::has(args, "tool");
    let select = if cmd.name == "install" { "locked" } else { "project" };
    let need = cmd.name == "uninstall" && !tool && !cmdargs::has(args, "all") && !cmdargs::has(args, "project");
    let bump = cmd.name == "upgrade" && cmdargs::has(args, "pin") && !cmdargs::has(args, "bump");
    var left: u8[>..] = [];
    var right: u8[>..] = [];
    var omit: u8[>..] = [];
    if cmd.name == "install" || cmd.name == "uninstall" {
        for item, index in args.entries {
            let next = grammar::option(item.index);
            for j in 0..index {
                let prior = grammar::option(args.entries[j].index);
                if (next.id == select && prior.positional) || (prior.id == select && next.positional)
                    || cmdargs::conflicts(next, prior) || cmdargs::conflicts(prior, next) {
                    left.append(prior.display);
                    right.append(next.display);
                    omit.append(next.id);
                    break;
                }
            }
            if omit.len > 0 { break; }
        }
    }
    if !need && !bump && omit.len == 0 { return 0; }
    var usage = str(cmd.path);
    if bump { usage.append(" --bump"); }
    for item in args.entries {
        let arg = grammar::option(item.index);
        if !arg.positional && arg.id != omit[..] { format(usage, " ", arg.display); }
    }
    usage.append(if need || (tool && omit[..] != "tool") { " <TOOL>..." } else { " [TOOL]..." });
    if omit.len > 0 {
        return cli::argument_error(str("the argument '", left[..], "' cannot be used with '", right[..], "'"), usage);
    }
    return cli::argument_error(str("the following required arguments were not provided:\n  ",
        if bump { "--bump" } else { "<TOOL>..." }), usage);
}

fn which(ctx: envrun::Context&, doc: const envcommand::Declarations&, name: const u8[:], machine: bool) -> i32 {
    for item in doc.entries {
        if !item.tool || item.removed || doc.data[item.name.start..item.name.end] != name { continue; }
        let root = envrun::declaration_root(ctx, doc, item.layer);
        for j in item.first..item.first+item.count {
            let span = doc.values[j];
            let request = doc.data[span.start..span.end];
            if request == "system" || starts_with(request, "path:") {
                ctx.search.clear();
                ctx.has_path = false;
                if !envrun::choose(ctx, name, request, root, false) { return 1; }
                if request == "system" { envrun::inherit_search(ctx); }
                let file = envrun::locate(ctx, name);
                if file.len > 0 { return report(name, file, machine); }
            } else {
                var row = toolstore::Receipt { .. };
                var layout = toolstore::Layout { .. };
                if toolstore::resolve(ctx.store, name, request, row, layout) {
                    return report(name, layout.program, machine);
                }
            }
        }
        return cmdout::fail(str("tool executable not found: ", name));
    }
    if toolstore::catalog(name).len == 0 {
        if !envrun::select(ctx, doc, false, false) { return 1; }
        let file = envrun::locate(ctx, name);
        if file.len > 0 { return report(name, file, machine); }
    }
    if !envcommand::name_ok(name, true) { return cmdout::fail(str("invalid tool name: ", name)); }
    var row = toolstore::Receipt { .. };
    let receipt = toolstore::child(ctx.store, "receipts", str(name, ".json"));
    if toolstore::read_receipt(row, receipt, name) {
        let archived = stat_kind(toolstore::receipt_path(ctx.store, row, ".archive.json"), false) == 1;
        let shim = str(row.executable[..], if ctx.windows && archived { ".cmd" } else { "" });
        let file = toolstore::child(ctx.store, "shims", shim);
        if stat_kind(file, false) == 1 { return report(name, file, machine); }
    }
    return cmdout::fail(str("tool not installed: ", name));
}

fn report(name: const u8[:], file: const u8[:], machine: bool) -> i32 {
    if !machine { return cmdout::write(str(file, "\n")); }
    if !unicode::valid_utf8(file) { return cmdout::fail("path contains invalid UTF-8 characters"); }
    return cmdout::write(str("{\"name\":", value::quoted(name), ",\"path\":", value::quoted(file), "}\n"));
}

fn install(ctx: envrun::Context&, doc: const envcommand::Declarations&, args: const cmdargs::Args&, pin: bool, machine: bool) -> i32 {
    let explicit = cmdargs::has(args, "tool");
    if pin && !explicit { return cmdout::fail("specify at least one tool"); }
    let target = if cmdargs::has(args, "global") { config::join_path(ctx.home, "env.acl") }
        else { config::join_path(ctx.project, ".aster/env.acl") };
    var file = envcommand::Declarations { .. };
    if pin && !envcommand::read(file, target) { return 1; }
    if explicit {
        if !arguments(ctx, doc, args, pin) { return 1; }
    } else if cmdargs::has(args, "locked") {
        if !envrun::locked(ctx, doc) { return 1; }
    } else if !envrun::select(ctx, doc, true, false) { return 1; }
    if pin {
        if !write_pins(ctx, file, target) { return 1; }
        var saved = envcommand::Declarations { .. };
        if !envcommand::read(saved, config::join_path(ctx.home, "env.acl")) ||
           !envcommand::ancestors(saved, ctx.project) || !envcommand::merge(saved) ||
           !envsources::track(ctx.store, saved.sources, ctx.windows) { return 1; }
    }
    if !ctx.windows && toolshims::rebuild(ctx.home, ctx.store) < 0 { return cmdout::fail("refresh command shims"); }
    if !pin && !envsources::track(ctx.store, doc.sources, ctx.windows) { return 1; }
    return emit(ctx, machine);
}

fn arguments(ctx: envrun::Context&, doc: const envcommand::Declarations&, args: const cmdargs::Args&, pin: bool) -> bool {
    let data = args.bytes[..];
    var requests: envrun::Pin[>..] = [];
    for item in args.entries {
        if grammar::option(item.index).id != "tool" { continue; }
        let raw = data[item.first..item.end];
        var seen = false;
        for prev in requests {
            if data[prev.first..prev.last] == raw { seen = true; break; }
        }
        if seen { continue; }
        let at = find(raw, "@");
        if at == 0 || (at >= 0 && at + 1 == raw.len) { return envrun::error(str("invalid tool pin: ", raw)); }
        let end = if at < 0 { item.end } else { item.first + at };
        let name = data[item.first..end];
        if toolstore::catalog(name).len == 0 { return envrun::error(str("unknown tool: ", name)); }
        if at >= 0 && !envcommand::version(data[end+1..item.end], 0) {
            return envrun::error(str("invalid tool version: ", data[end+1..item.end]));
        }
        requests.push(envrun::Pin { first: item.first, end: end, version: if at < 0 { item.end } else { end + 1 }, last: item.end });
    }
    let project = str(ctx.project[..]);
    for item in requests {
        let name = data[item.first..item.end];
        let implicit = item.version == item.last;
        var declared = false;
        if implicit && !pin {
            for entry in doc.entries {
                if !entry.tool || entry.removed || doc.data[entry.name.start..entry.name.end] != name { continue; }
                let root = envrun::declaration_root(ctx, doc, entry.layer);
                for j in entry.first..entry.first+entry.count {
                    let ref = doc.values[j];
                    if !envrun::choose(ctx, name, doc.data[ref.start..ref.end], root, true) { return false; }
                }
                declared = true;
                break;
            }
        }
        if declared { continue; }
        let request = if implicit { "latest" } else { data[item.version..item.last] };
        if !envrun::choose(ctx, name, request, project, true, implicit && pin) { return false; }
    }
    return true;
}

fn write_pins(ctx: const envrun::Context&, doc: envcommand::Declarations&, file: const u8[:]) -> bool {
    var destination: u8[>..] = [];
    if stat_kind(file, false) == 0 { destination.append(file); }
    else if !realpath(file, destination) { return envrun::error(str("cannot resolve env acl: ", file)); }
    doc.layer++;
    for record, index in ctx.records {
        let name = record.receipt.name[..];
        var seen = false;
        for i in index { if ctx.records[i].receipt.name[..] == name { seen = true; break; } }
        if seen { continue; }
        let start = doc.values.len;
        for i in index..ctx.records.len {
            let row = ctx.records[i];
            if row.receipt.name[..] != name { continue; }
            var pin: u8[>..] = [];
            if row.origin == .System { pin.append("system"); }
            else if row.origin == .Path {
                let root = ctx.data[row.program.start..row.program.end];
                if !unicode::valid_utf8(root) { return envrun::error("external tool path cannot be represented in UTF-8 ACL"); }
                format(pin, "path:", root);
            } else { pin.append(row.receipt.version[..]); }
            var repeated = false;
            for j in start..doc.values.len {
                let prev = doc.values[j];
                if doc.data[prev.start..prev.end] == pin[..] { repeated = true; break; }
            }
            if !repeated { envcommand::add_value(doc, pin); }
        }
        envcommand::add_entry(doc, true, name, start);
    }
    return envcommand::merge(doc) && envcommand::publish(doc, file, destination);
}

fn emit(ctx: const envrun::Context&, machine: bool) -> i32 {
    var out: u8[>..] = [];
    if machine { out.push('['); }
    else if ctx.records.len == 0 { out.append("Nothing to install.\n"); }
    for row, index in ctx.records {
        let name = row.receipt.name[..];
        let version = if row.origin == .Managed { row.receipt.version[..] } else { ctx.data[row.request.start..row.request.end] };
        if machine {
            if index > 0 { out.push(','); }
            format(out, "\n  {\n    \"name\": ", value::quoted(name), ",\n    \"version\": ", value::quoted(version),
                ",\n    \"executable\": ", value::quoted(row.receipt.executable));
            if row.origin != .Managed {
                format(out, ",\n    \"origin\": \"", if row.origin == .System { "system" } else { "path" }, "\"");
            }
            out.append("\n  }");
        } else if row.origin == .System { format(out, "Using system ", name, ".\n"); }
        else if row.origin == .Path { format(out, "Using ", name, " from ", version, ".\n"); }
        else { format(out, "installed ", name, " ", version, "\n"); }
    }
    if machine { out.append(if ctx.records.len == 0 { "]\n" } else { "\n]\n" }); }
    return cmdout::write(out);
}
