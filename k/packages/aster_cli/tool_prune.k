// A current pointer alone does not keep an installation alive. The union of
// all tracked declarations, user selections and native process paths does.
namespace toolprune;
import std;
import os;
import path;
import aster_os;
import aster_core.config_paths;
import .command_args;
import .command_help;
import .command_output;
import .env_command;
import .env_runtime;
import .env_sources;
import .tool_store;
import .tool_shims;
import .tool_remove;

fn matches(names: const u8[:], name: const u8[:]) -> bool {
    if names.len == 0 { return true; }
    for selected in split(names, 0) { if selected == name { return true; } }
    return false;
}

fn retain(needed: toolremove::Plan&, file: const u8[:], root: const u8[:], names: const u8[:]) -> bool {
    var doc = envcommand::Declarations { .. };
    if !envcommand::read(doc, file) || !envcommand::merge(doc) { return false; }
    for entry in doc.entries {
        if !entry.tool || entry.removed { continue; }
        let name = doc.data[entry.name.start..entry.name.end];
        if !matches(names, name) { continue; }
        for j in entry.first..entry.first+entry.count {
            let v = doc.values[j];
            if !toolremove::declaration(needed, root, name, doc.data[v.start..v.end]) { return false; }
        }
    }
    return true;
}

fn contains_install(plan: const toolremove::Plan&, row: const toolstore::Receipt&) -> bool {
    for item in plan.selected {
        if item.name[..] == row.name[..] && item.version[..] == row.version[..] { return true; }
    }
    return false;
}

fn select(plan: toolremove::Plan&, ctx: const envrun::Context&, names: const u8[:], sources: const envsources::Paths&) -> bool {
    var needed = toolremove::Plan { .. };
    for source in sources.rows {
        if !retain(needed, sources.bytes[source.first..source.last], ctx.store, names) { return false; }
    }
    if !retain(needed, config::join_path(ctx.home, "env.acl"), ctx.store, names) { return false; }
    var rows: toolstore::Receipt[>..] = [];
    if !toolremove::inventory(ctx.store, rows) { return false; }
    if rows.len == 0 { return true; }
    var active: u8[>..] = [];
    if !volume::running_paths(config::join_path(ctx.store, "installs"), active) {
        return envrun::error("invalid environment tracking: cannot inspect running tools");
    }
    for row in rows {
        if !matches(names, row.name) || contains_install(needed, row) { continue; }
        let folder = toolstore::installation(ctx.store, row);
        var used = false;
        for file in split(active[..], 0) {
            if starts_with(file, folder) && (file.len == folder.len || path::is_sep(file[folder.len])) {
                used = true;
                break;
            }
        }
        if !used { plan.selected.push(copy(row)); }
    }
    return true;
}

fn forget(store: const u8[:], file: const u8[:], schema: const u8[:]) -> bool {
    let handle = envsources::lock(store);
    if handle == 0 { return false; }
    defer filelock::release(handle);
    var all = envsources::Paths { .. };
    if !envsources::read(file, schema, all) { return false; }
    var kept = envsources::Paths { .. };
    for item in all.rows {
        let path = all.bytes[item.first..item.last];
        let kind = stat_kind(path, true);
        if kind < 0 { return envrun::error(str("inspect tracked declaration: ", path)); }
        if kind != 0 && !envsources::insert(kept, path) { return false; }
    }
    return kept.rows.len == all.rows.len || envsources::write(file, schema, kept);
}

fn load(ctx: const envrun::Context&, sources: envsources::Paths&) -> bool {
    let file = config::join_path(ctx.store, "env-sources-v1.json");
    let schema = if ctx.windows { "aster.use.env-sources.windows.v1" } else { "aster.use.env-sources.unix.v1" };
    return envsources::read(file, schema, sources);
}

fn run(ctx: const envrun::Context&, args: const cmdargs::Args&, machine: bool) -> i32 {
    let tools = cmdargs::has(args, "tools");
    let configs = cmdargs::has(args, "configs");
    let code = cmdargs::has(args, "dry_run_code");
    let preview = code || cmdargs::has(args, "dry_run");
    var names: u8[>..] = [];
    if tools || !configs {
        for item in args.entries {
            if grammar::option(item.index).id != "tool" { continue; }
            let name = args.bytes[item.first..item.end];
            names.append(name);
            names.push(0);
            if !envcommand::name_ok(name, true) { return cmdout::fail(str("invalid tool name: ", name)); }
        }
    }
    var sources = envsources::Paths { .. };
    if !load(ctx, sources) { return 1; }
    var plan = toolremove::Plan { .. };
    if (tools || !configs) && !select(plan, ctx, names, sources) { return 1; }
    var stale = 0;
    if configs || !tools {
        for item in sources.rows {
            let path = sources.bytes[item.first..item.last];
            let kind = stat_kind(path, true);
            if kind < 0 { return cmdout::fail(str("inspect tracked declaration: ", path)); }
            if kind == 0 { stale++; }
        }
    }
    if !preview {
        if plan.selected.len > 0 {
            for row in plan.selected { write_stderr(str("Unused ", row.name[..], "@", row.version[..], "\n")); }
            let allowed = toolremove::confirm(plan.selected.len, cmdargs::has(args, "yes"), "unused-version cleanup");
            if allowed < 0 { return 1; }
            if allowed == 0 { return 0; }
            if !toolremove::remove_selected(ctx, plan, false) { return 1; }
        }
        if configs || !tools {
            let file = config::join_path(ctx.store, "env-sources-v1.json");
            let schema = if ctx.windows { "aster.use.env-sources.windows.v1" } else { "aster.use.env-sources.unix.v1" };
            if !forget(ctx.store, file, schema) { return 1; }
        }
        if !ctx.windows && plan.selected.len > 0 && toolshims::rebuild(ctx.home, ctx.store) < 0 {
            return cmdout::fail("rebuild command shims");
        }
    }
    var out: u8[>..] = [];
    if machine { format(out, "{\"dryRun\":", preview, ",\"configs\":", stale, ",\"tools\":"); }
    toolremove::describe(out, plan, machine, preview);
    if machine { out.append("}\n"); }
    else { format(out, if preview { "Would forget " } else { "Forgot " }, stale, " missing configuration record(s).\n"); }
    let result = cmdout::write(out);
    return if code && plan.selected.len > 0 { 1 } else { result };
}
