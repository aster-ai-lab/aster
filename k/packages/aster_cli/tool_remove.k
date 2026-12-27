// Plan from recorded identities, including versions with a missing
// executable. Validate the whole request before touching an installation.
namespace toolremove;
import std;
import os;
import path;
import text.unicode;
import aster_json;
import aster_os;
import aster_core.config_paths;
import .tool_store;
import .tool_version;
import .tool_shims;
import .env_runtime;
import .env_command;
import .env_sources;
import .command_args;
import .command_help;
import .command_output;

struct Request { name: u8[..255] = "", version: u8[..1024] = "" }
root struct Plan {
    selected: toolstore::Receipt[>..] = [],
    requested: Request[>..] = [],
    project: u8[>..] = [],
}

fn include(plan: Plan&, row: const toolstore::Receipt&) {
    for other in plan.selected {
        if other.name[..] == row.name[..] && other.version[..] == row.version[..] { return; }
    }
    plan.selected.push(copy(row));
}

fn declaration(plan: Plan&, root: const u8[:], name: const u8[:], raw: const u8[:]) -> bool {
    if raw == "system" || starts_with(raw, "path:") { return true; }
    if toolstore::catalog(name).len == 0 { return envrun::error(str("unknown tool: ", name)); }
    if contains(raw, ':') && !starts_with(raw, "prefix:") && !starts_with(raw, "sub-") {
        return envrun::error(str("unsupported tool version request: ", raw));
    }
    var row = toolstore::Receipt { .. };
    var layout = toolstore::Layout { .. };
    if toolstore::resolve(root, name, raw, row, layout, false, true) { include(plan, row); }
    else if layout.reason.len > 0 { return envrun::error(layout.reason); }
    else if starts_with(raw, "sub-") && ends_with(raw, ":latest") {
        var listing = toolstore::Index { .. };
        let spec = toolstore::catalog(name);
        if !toolstore::cache(root, spec, listing) || !listing.found {
            return envrun::error(str("cached version metadata missing for ", spec,
                "; refresh with \x60aster tool ls-remote\x60 while online"));
        }
    }
    return true;
}

fn inventory(root: const u8[:], rows: toolstore::Receipt[>..]&, names: const u8[:] = "") -> bool {
    var reason: u8[>..] = [];
    if names.len == 0 {
        let handle = envsources::lock(root);
        if handle == 0 { return false; }
        defer filelock::release(handle);
        if toolstore::inventory(root, rows, reason) { return true; }
    } else if toolstore::inventory(root, rows, reason, names) { return true; }
    return envrun::error(if reason.len == 0 { "invalid tool installation" } else { reason[..] });
}

fn project(plan: Plan&, ctx: const envrun::Context&, machine: bool) -> bool {
    var dir = ctx.project[..];
    loop {
        let file = config::join_path(dir, ".aster/env.acl");
        if stat_kind(file, false) != 0 {
            var doc = envcommand::Declarations { .. };
            if !envcommand::read(doc, file) || !envcommand::merge(doc) { return false; }
            if machine && !unicode::valid_utf8(dir) { return envrun::error("path contains invalid UTF-8 characters"); }
            plan.project.append(dir);
            for entry in doc.entries {
                if !entry.tool || entry.removed { continue; }
                let name = doc.data[entry.name.start..entry.name.end];
                for j in entry.first..entry.first+entry.count {
                    let v = doc.values[j];
                    if !declaration(plan, ctx.store, name, doc.data[v.start..v.end]) { return false; }
                }
            }
            return true;
        }
        let parent = path::dir(dir);
        if parent.len == 0 || parent == dir { break; }
        dir = parent;
    }
    return envrun::error("no project environment declaration found");
}

fn request(plan: Plan&, root: const u8[:], raw: const u8[:], rows: const toolstore::Receipt[:], all: bool) -> bool {
    let name, version, explicit = split_once(raw, '@');
    var selection = Request { .. };
    if name.len > selection.name.cap || !envcommand::name_ok(name, true) {
        return envrun::error(str("invalid tool name: ", name));
    }
    if explicit && (version.len > selection.version.cap || !envcommand::version(version, 0)) {
        return envrun::error(str("invalid tool version: ", version));
    }
    selection.name = name;
    if explicit { selection.version = version; }
    plan.requested.push(selection);
    if explicit {
        for row in rows {
            if row.name[..] == name && row.version[..] == version { include(plan, row); return true; }
        }
        if version == "system" || (contains(version, ':') && !starts_with(version, "sub-") && !starts_with(version, "prefix:")) {
            return envrun::error(str("unsupported tool version request: ", version));
        }
    }
    var matches = 0;
    var first = -1;
    for row, i in rows {
        if row.name[..] != name { continue; }
        if first < 0 { first = i; }
        if explicit && (version == "latest" || contains(version, ':') || !toolversion::matches(version, row.version)) { continue; }
        matches++;
        if matches > 1 && !all {
            return envrun::error(str("multiple installed versions match ", raw,
                "; use --all to remove all matching versions"));
        }
        include(plan, row);
    }
    if first >= 0 && matches == 0 && explicit {
        var listing = toolstore::Index { .. };
        let spec = rows[first].spec[..];
        if !toolstore::cache(root, spec, listing) { return envrun::error("invalid version cache"); }
        if !listing.found {
            return envrun::error(str("cached version metadata missing for ", spec,
                "; refresh with \x60aster tool ls-remote\x60 while online"));
        }
        var effective: u8[>..] = [];
        if !toolversion::effective(listing.releases, listing.aliases, version, effective) { return false; }
        let index = toolversion::select_version(listing.releases, effective);
        if index >= 0 {
            for row in rows {
                if row.name[..] == name && row.version[..] == listing.releases[index].id[..] { include(plan, row); break; }
            }
        }
    }
    return true;
}

fn confirm(count: i64, yes: bool, message: const u8[:]) -> i32 {
    if yes { return 1; }
    if !is_tty(0) {
        cmdout::fail(str(message, " requires confirmation; pass --yes to uninstall non-interactively"));
        return -1;
    }
    write_stderr(str("Remove ", count, " installed version", if count == 1 { "" } else { "s" }, "? [y/N] "));
    var answer: u8[>..] = [];
    var buf: u8[16] = [0; 16];
    let n = duplex::stdin_chunk(buf[..]);
    if n < 0 { return -1; }
    answer.append(trim(buf[..n]));
    to_lower(answer[..]);
    if answer[..] == "yes" || answer[..] == "y" { return 1; }
    write_stderr("Cancelled.\n");
    return 0;
}

fn unpin(plan: const Plan&, file: const u8[:], doc: envcommand::Declarations&) -> bool {
    var changed = false;
    for entry, index in doc.entries {
        if !entry.tool || entry.removed { continue; }
        let name = doc.data[entry.name.start..entry.name.end];
        var kept = 0;
        for j in entry.first..entry.first+entry.count {
            let value = doc.values[j];
            let raw = doc.data[value.start..value.end];
            var remove = false;
            for query in plan.requested {
                if query.name[..] != name { continue; }
                if query.version.len == 0 || query.version[..] == raw { remove = true; break; }
                for item in plan.selected {
                    if item.name[..] == name && item.version[..] == raw { remove = true; break; }
                }
            }
            if remove { changed = true; continue; }
            doc.values[entry.first+kept] = value;
            kept++;
        }
        doc.entries[index].count = kept;
        doc.entries[index].removed = kept == 0;
    }
    if !changed { return true; }
    var dest: u8[>..] = [];
    if !realpath(file, dest) { return envrun::error(str("cannot resolve env acl: ", file)); }
    return envcommand::publish(doc, file, dest);
}

// Use the native directory iterator so embedded newlines in file names
// cannot split an entry. Links inside an owned install are unlinked in place.
fn tree(folder: const u8[:]) -> bool {
    if stat_kind(folder, false) == 0 { return true; }
    if stat_kind(folder, false) != 2 { return false; }
    var paths = str(folder);
    var dirs: envcommand::Span[>..] = [];
    dirs.push(envcommand::Span { start: 0, end: folder.len });
    var i = 0;
    while i < dirs.len {
        let dir = dirs[i];
        i++;
        let parent = str(paths[dir.start..dir.end]);
        var entries: dirscan::Entry[>..] = [];
        if !dirscan::read(parent, entries) { return false; }
        for item in entries {
            let file = config::join_path(parent, item.name);
            if item.kind == 2 {
                dirs.push(envcommand::Span { start: paths.len, end: paths.len + file.len });
                paths.append(file[..]);
            } else if !os::delete_file(file) && !(item.kind == 3 && os::delete_dir(file)) { return false; }
        }
    }
    while i > 0 {
        i--;
        let dir = dirs[i];
        if !os::delete_dir(paths[dir.start..dir.end]) { return false; }
    }
    return true;
}

fn remove_file(file: const u8[:]) -> bool {
    let kind = stat_kind(file, false);
    return kind == 0 || (kind == 1 && os::delete_file(file));
}

fn remove_one(ctx: const envrun::Context&, row: const toolstore::Receipt&) -> bool {
    let root = ctx.store[..];
    let name = row.name[..];
    let version = row.version[..];
    let installs = toolstore::child(root, "installs", name);
    let records = toolstore::child(root, "receipts", name);
    if stat_kind(config::join_path(root, "installs"), false) != 2 || stat_kind(installs, false) != 2 ||
       stat_kind(config::join_path(root, "receipts"), false) != 2 ||
       (stat_kind(records, false) != 2 && stat_kind(records, false) != 0) { return false; }
    var active: u8[>..] = [];
    if !toolstore::current(root, name, active) { return false; }
    if active[..] == version {
        var current = toolstore::Receipt { .. };
        let file = toolstore::child(root, "receipts", str(name, ".json"));
        if !toolstore::read_receipt(current, file, name, version) || current.sha[..] != row.sha[..] ||
           current.executable[..] != row.executable[..] || current.spec[..] != row.spec[..] ||
           current.installed != row.installed { return false; }
        let folder = config::join_path(root, "shims");
        if stat_kind(folder, false) != 0 {
            if stat_kind(folder, false) != 2 { return false; }
            let archived = stat_kind(toolstore::receipt_path(root, row, ".archive.json"), false) != 0;
            if archived {
                var names: toolshims::Command[>..] = [];
                if !toolshims::collect(names, root, row) { return false; }
                for entry in names {
                    let shim = str(entry.name[..], if ctx.windows { ".cmd" } else { "" });
                    if !remove_file(config::join_path(folder, shim)) { return false; }
                }
            } else if !remove_file(config::join_path(folder, row.executable)) { return false; }
        }
        if !remove_file(toolstore::child(root, "current", name)) || !remove_file(file) { return false; }
    }
    if !tree(toolstore::installation(root, row)) { return false; }
    for suffix in [".files.json", ".archive.json", ".json"] {
        if !remove_file(toolstore::receipt_path(root, row, suffix)) { return false; }
    }
    return true;
}

fn remove_selected(ctx: const envrun::Context&, plan: const Plan&, all: bool) -> bool {
    let lock = envsources::lock(ctx.store);
    if lock == 0 { return false; }
    defer filelock::release(lock);
    for row in plan.selected {
        if !remove_one(ctx, row) { return envrun::error(str("remove tool installation: ", row.name[..], "@", row.version[..])); }
    }
    if all {
        for query in plan.requested {
            if query.version.len != 0 { continue; }
            let name = query.name[..];
            for parent in ["installs", "receipts", "current"] {
                let folder = config::join_path(ctx.store, parent);
                if stat_kind(folder, false) == 0 { continue; }
                if stat_kind(folder, false) != 2 { return envrun::error(str("invalid tool store directory: ", folder[..])); }
                if parent == "current" {
                    if !remove_file(config::join_path(folder, name)) { return envrun::error("remove tool pointer"); }
                    continue;
                }
                if parent == "receipts" && (!remove_file(config::join_path(folder, str(name, ".json"))) ||
                    !remove_file(config::join_path(folder, str(name, ".failure.json")))) { return envrun::error("remove tool receipt"); }
                if !tree(config::join_path(folder, name)) { return envrun::error("remove tool directory"); }
            }
        }
    }
    return true;
}

fn describe(out: u8[>..]&, plan: const Plan&, machine: bool, preview: bool) {
    if machine { out.push('['); }
    for row, i in plan.selected {
        if machine {
            if i > 0 { out.push(','); }
            format(out, "{\"name\":", value::quoted(row.name), ",\"version\":", value::quoted(row.version), "}");
        } else {
            format(out, if preview { "Would remove " } else { "Removed " }, row.name[..], "@", row.version[..], ".\n");
        }
    }
    if machine { out.push(']'); }
}

fn run(ctx: const envrun::Context&, args: const cmdargs::Args&, machine: bool) -> i32 {
    let all = cmdargs::has(args, "all");
    let drop_pin = cmdargs::has(args, "unpin");
    let local = cmdargs::has(args, "project");
    let code = cmdargs::has(args, "dry_run_code");
    let preview = code || cmdargs::has(args, "dry_run");
    let file = config::join_path(ctx.project, ".aster/env.acl");
    var doc = envcommand::Declarations { .. };
    if drop_pin && (!envcommand::read(doc, file) || !envcommand::merge(doc)) { return 1; }
    var plan = Plan { .. };
    var count = 0;
    if local {
        if !project(plan, ctx, machine) { return 1; }
    } else {
        var rows: toolstore::Receipt[>..] = [];
        var names: u8[>..] = [];
        for item in args.entries {
            if grammar::option(item.index).id != "tool" { continue; }
            let name, _, _ = split_once(args.bytes[item.first..item.end], '@');
            names.append(name);
            names.push(0);
        }
        if !inventory(ctx.store, rows, names) { return 1; }
        for item in args.entries {
            if grammar::option(item.index).id != "tool" { continue; }
            let raw = args.bytes[item.first..item.end];
            if !request(plan, ctx.store, raw, rows, all) { return 1; }
            count++;
        }
        if count == 0 && all {
            for row in rows {
                if plan.requested.len > 0 && plan.requested[plan.requested.len-1].name[..] == row.name[..] { continue; }
                if !request(plan, ctx.store, row.name, rows, true) { return 1; }
            }
        }
    }
    if !preview && local && plan.selected.len > 0 {
        for row in plan.selected {
            write_stderr(str(row.name[..], "@", row.version[..], " requested by ", plan.project[..], "\n"));
        }
        let allowed = confirm(plan.selected.len, cmdargs::has(args, "yes"), "project removal");
        if allowed < 0 { return 1; }
        if allowed == 0 {
            if machine {
                return cmdout::write(str("{\"cancelled\":true,\"project\":", value::quoted(plan.project), ",\"tools\":[]}\n"));
            }
            return 0;
        }
    }
    if !preview {
        if !remove_selected(ctx, plan, all) { return 1; }
        if drop_pin && !unpin(plan, file, doc) { return 1; }
        if !ctx.windows && toolshims::rebuild(ctx.home, ctx.store) < 0 { return cmdout::fail("rebuild command shims"); }
    }
    let raw = cmdargs::get(args, "tool");
    var out: u8[>..] = [];
    if machine { out.append("{\"tools\":"); }
    describe(out, plan, machine, preview);
    if machine {
        format(out, ",\"unpin\":", drop_pin, ",\"dryRun\":", preview);
        if local { format(out, ",\"project\":", value::quoted(plan.project)); }
        if count == 1 {
            format(out, if preview { ",\"tool\":" } else { ",\"removed\":" }, value::quoted(raw),
                if preview { ",\"wouldRemove\":[" } else { ",\"versions\":[" });
            for row, i in plan.selected {
                if i > 0 { out.push(','); }
                out.append(value::quoted(row.version)[..]);
            }
            out.push(']');
        }
        out.append("}\n");
    } else if plan.selected.len == 0 {
        if count == 1 { format(out, "No installed version matches ", raw, ".\n"); }
        else { out.append("No installed versions match the requested tools.\n"); }
    }
    let status = cmdout::write(out);
    return if code && plan.selected.len > 0 { 1 } else { status };
}
