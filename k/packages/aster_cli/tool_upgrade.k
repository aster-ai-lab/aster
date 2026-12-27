// Resolve a complete upgrade before publishing any offline selection. User
// declarations, ancestor projects and the working directory keep ownership of
// their pins across a bump.
namespace toolupgrade;
import std;
import os;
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
import .tool_release;
import .tool_shims;
import .tool_version;
import .tool_activate;
import .tool_integrity;
import .tool_remove;
import .tool_prune;

struct Request {
    name: u8[..255] = "",
    raw: envcommand::Span = envcommand::Span { .. },
    pin: envcommand::Span = envcommand::Span { .. },
    owner: i64 = 0,
    order: i64 = 0,
    explicit: bool = false,
    excluded: bool = false,
    version: u8[..255] = "",
    previous: u8[..255] = "",
    changed: bool = false,
}

root struct Plan {
    data: u8[>..] = [],
    rows: Request[>..] = [],
    bump: bool = false,
    pin: bool = false,
}

fn add(plan: Plan&, name: const u8[:], raw: const u8[:], owner: i64, explicit: bool) -> bool {
    if name.len > 255 { return envrun::error(str("unknown tool: ", name)); }
    for row in plan.rows {
        if row.name[..] == name && row.explicit == explicit && plan.data[row.raw.start..row.raw.end] == raw { return true; }
    }
    var entry = Request { owner: owner, explicit: explicit, order: plan.rows.len, .. };
    entry.name = name;
    entry.raw = envcommand::Span { start: plan.data.len, end: plan.data.len + raw.len };
    entry.pin = entry.raw;
    plan.data.append(raw);
    plan.rows.push(entry);
    return true;
}

fn declared(plan: Plan&, doc: const envcommand::Declarations&, entry: envcommand::Entry) -> bool {
    let name = doc.data[entry.name.start..entry.name.end];
    for j in entry.first..entry.first+entry.count {
        let item = doc.values[j];
        if !add(plan, name, doc.data[item.start..item.end], entry.layer, false) { return false; }
    }
    return true;
}

fn select(plan: Plan&, doc: const envcommand::Declarations&, args: const cmdargs::Args&) -> bool {
    if !cmdargs::has(args, "tool") {
        for entry in doc.entries {
            if entry.tool && !entry.removed && !declared(plan, doc, entry) { return false; }
        }
    }
    for key in ["tool", "exclude"] {
        for item in args.entries {
            if grammar::option(item.index).id != key { continue; }
            let raw = args.bytes[item.first..item.end];
            let name, request, explicit = split_once(raw, '@');
            if explicit && (name.len == 0 || request.len == 0) { return envrun::error(str("invalid tool pin: ", raw)); }
            if toolstore::catalog(name).len == 0 { return envrun::error(str("unknown tool: ", name)); }
            if key == "exclude" {
                for i in plan.rows.len { if plan.rows[i].name[..] == name { plan.rows[i].excluded = true; } }
                continue;
            }
            var owner = 0;
            for entry in doc.entries {
                if !entry.tool || entry.removed || doc.data[entry.name.start..entry.name.end] != name { continue; }
                owner = entry.layer;
                if !explicit && !declared(plan, doc, entry) { return false; }
                break;
            }
            if explicit {
                if !add(plan, name, request, owner, true) { return false; }
            } else if owner == 0 { return envrun::error(str("tool has no active declaration: ", name)); }
        }
    }
    sort(plan.rows[..]) { a, b =>
        let by_name = compare(a.name, b.name);
        by_name < 0 || (by_name == 0 && a.order < b.order)
    }
    return true;
}

fn bump(raw: const u8[:], target: const u8[:], out: u8[>..]&) -> bool {
    if raw == "latest" { out.append(raw); return true; }
    var precision = 1;
    var number = false;
    for byte in raw {
        if byte == '.' && number { precision++; number = false; }
        else if ascii::is_digit(byte) { number = true; }
        else { number = false; break; }
    }
    if !number { return envrun::error(str("--bump needs an explicit tool@request for ", raw)); }
    var first = 0;
    while first < target.len && target[first] == 'v' { first++; }
    var count = 0;
    for value in split(target[first..], '.') {
        if count > 0 { out.push('.'); }
        out.append(value);
        count++;
        if count == precision { return true; }
    }
    return envrun::error(str("cannot preserve version precision for ", raw, " → ", target));
}

fn resolve(plan: Plan&, ctx: const envrun::Context&) -> bool {
    for i in plan.rows.len {
        var row = plan.rows[i];
        if row.excluded { continue; }
        let raw = str(plan.data[row.raw.start..row.raw.end]);
        if !envcommand::version(raw, 0) { return envrun::error(str("invalid tool version: ", raw[..])); }
        if raw[..] == "system" || starts_with(raw, "path:") { continue; }
        let name = row.name[..];
        let spec = toolstore::catalog(name);
        if spec.len == 0 { return envrun::error(str("unknown tool: ", name)); }
        if contains(raw, ':') && !starts_with(raw, "prefix:") && !starts_with(raw, "sub-") {
            return envrun::error(str("unsupported tool version request: ", raw[..]));
        }
        if !ctx.offline && !toolmeta::refresh(ctx.store, name) { return false; }
        var listing = toolstore::Index { .. };
        if !toolstore::cache(ctx.store, spec, listing) {
            return envrun::error(if listing.reason.len > 0 { listing.reason[..] } else { "invalid tool spec: version cache identity mismatch" });
        }
        if !listing.found {
            return envrun::error(str("cached version metadata missing for ", spec,
                "; refresh with \x60aster tool ls-remote\x60 while online"));
        }
        let request = if plan.bump && !row.explicit { "latest" } else { raw[..] };
        var effective: u8[>..] = [];
        if !toolversion::effective(listing.releases, listing.aliases, request, effective) {
            return envrun::error(str("no version matches request: ", request));
        }
        let target = toolversion::select_version(listing.releases, effective);
        if target < 0 { return envrun::error(str("no version matches request: ", request)); }
        row.version = listing.releases[target].id;
        var receipt = toolstore::Receipt { .. };
        var layout = toolstore::Layout { .. };
        if toolstore::resolve(ctx.store, name, raw, receipt, layout) { row.previous = receipt.version; }
        else if layout.reason.len > 0 { return envrun::error(layout.reason); }
        var pin: u8[>..] = [];
        if !plan.bump || (row.explicit && !plan.pin) { pin.append(raw[..]); }
        else if plan.pin { pin.append(row.version[..]); }
        else if !bump(raw, row.version, pin) { return false; }
        row.changed = row.version[..] != row.previous[..] || (plan.bump && pin[..] != raw[..]);
        row.pin = envcommand::Span { start: plan.data.len, end: plan.data.len + pin.len };
        plan.data.append(pin[..]);
        plan.rows[i] = row;
    }
    return true;
}

fn write_file_pins(plan: const Plan&, layer: i64, file: const u8[:]) -> bool {
    var doc = envcommand::Declarations { .. };
    if !envcommand::read(doc, file) { return false; }
    doc.layer++;
    var changed = false;
    for row, index in plan.rows {
        if row.excluded || row.owner != layer || (index > 0 && plan.rows[index-1].name[..] == row.name[..]) { continue; }
        let first = doc.values.len;
        let name = row.name[..];
        for j in index..plan.rows.len {
            let item = plan.rows[j];
            if item.name[..] != name { break; }
            let pin = plan.data[item.pin.start..item.pin.end];
            var seen = false;
            for k in first..doc.values.len {
                let span = doc.values[k];
                if doc.data[span.start..span.end] == pin { seen = true; break; }
            }
            if !seen { envcommand::add_value(doc, pin); }
        }
        var equal = false;
        for entry in doc.entries {
            if !entry.tool || doc.data[entry.name.start..entry.name.end] != name || entry.count != doc.values.len - first { continue; }
            equal = true;
            for j in entry.count {
                let a = doc.values[entry.first+j];
                let b = doc.values[first+j];
                if doc.data[a.start..a.end] != doc.data[b.start..b.end] { equal = false; break; }
            }
            break;
        }
        if equal { continue; }
        envcommand::add_entry(doc, true, name, first);
        changed = true;
    }
    if !changed { return true; }
    var destination: u8[>..] = [];
    if stat_kind(file, false) == 0 { destination.append(file); }
    else if !realpath(file, destination) { return envrun::error(str("cannot resolve env acl: ", file)); }
    return envcommand::merge(doc) && envcommand::publish(doc, file, destination);
}

fn prune(plan: const Plan&, ctx: const envrun::Context&) -> bool {
    var names: u8[>..] = [];
    for item in plan.rows {
        if item.version.len == 0 { continue; }
        names.append(item.name[..]);
        names.push(0);
    }
    if names.len == 0 { return true; }
    var unused = toolremove::Plan { .. };
    var sources = envsources::Paths { .. };
    if !toolprune::load(ctx, sources) || !toolprune::select(unused, ctx, names, sources) { return false; }
    var expired = toolremove::Plan { .. };
    for row in unused.selected {
        for item in plan.rows {
            if item.name[..] == row.name[..] && item.previous[..] == row.version[..] && item.version[..] != row.version[..] {
                toolremove::include(expired, row);
                break;
            }
        }
    }
    return expired.selected.len == 0 || toolremove::remove_selected(ctx, expired, false);
}

fn apply(plan: const Plan&, doc: const envcommand::Declarations&, ctx: const envrun::Context&, cleanup: bool) -> bool {
    var remaining: i64 = toolcheck::MAX_BYTES;
    for row in plan.rows {
        if row.version.len == 0 { continue; }
        if !ctx.offline && !toolrelease::ensure(ctx.store, row.name, row.version, ctx.identity, ctx.windows) { return false; }
        var receipt = toolstore::Receipt { .. };
        if !toolactivate::verify(ctx.store, row.name, row.version, receipt, remaining) { return false; }
    }
    for row in plan.rows {
        if row.version.len != 0 && !toolactivate::activate(ctx.store, row.name, row.version, ctx.windows) { return false; }
    }
    if plan.bump {
        for row, index in plan.rows {
            if row.excluded { continue; }
            var seen = false;
            for j in index {
                if !plan.rows[j].excluded && plan.rows[j].owner == row.owner { seen = true; break; }
            }
            if seen { continue; }
            if row.owner == 0 {
                if !write_file_pins(plan, 0, config::join_path(ctx.project, ".aster/env.acl")) { return false; }
            } else {
                var layer = 0;
                for source in split(doc.sources, 0) {
                    if source.len == 0 { continue; }
                    layer++;
                    if layer == row.owner && !write_file_pins(plan, layer, source) { return false; }
                }
            }
        }
    }
    var saved = envcommand::Declarations { .. };
    if !envcommand::read(saved, config::join_path(ctx.home, "env.acl")) ||
       !envcommand::ancestors(saved, ctx.project) || !envcommand::merge(saved) ||
       !envsources::track(ctx.store, saved.sources, ctx.windows) { return false; }
    if cleanup && !prune(plan, ctx) { return false; }
    if !ctx.windows && toolshims::rebuild(ctx.home, ctx.store) < 0 { return envrun::error("refresh command shims"); }
    return true;
}

fn run(ctx: const envrun::Context&, doc: const envcommand::Declarations&, args: const cmdargs::Args&, machine: bool) -> i32 {
    let code = cmdargs::has(args, "dry_run_code");
    let preview = code || cmdargs::has(args, "dry_run");
    var plan = Plan { bump: cmdargs::has(args, "bump"), pin: cmdargs::has(args, "pin"), .. };
    if !select(plan, doc, args) || !resolve(plan, ctx) { return 1; }
    if !preview && !apply(plan, doc, ctx, cmdargs::has(args, "prune")) { return 1; }
    var changed = false;
    var out: u8[>..] = [];
    if machine { out.push('['); }
    for item in plan.rows {
        if item.version.len == 0 { continue; }
        changed = changed || item.changed;
        if machine {
            if out.len > 1 { out.push(','); }
            format(out, "\n  {\n    \"name\": ", value::quoted(item.name), ",\n    \"previous\": ");
            if item.previous.len > 0 { out.append(value::quoted(item.previous)[..]); }
            else { out.append("null"); }
            format(out, ",\n    \"version\": ", value::quoted(item.version),
                ",\n    \"request\": ", value::quoted(plan.data[item.pin.start..item.pin.end]),
                ",\n    \"changed\": ", item.changed, "\n  }");
        } else if item.changed {
            format(out, item.name[..], "\t", if item.previous.len > 0 { item.previous[..] } else { "missing" },
                " → ", item.version[..], if preview { " (preview)\n" } else { "\n" });
        }
    }
    if machine { out.append(if out.len > 1 { "\n]\n" } else { "]\n" }); }
    else if !changed { out.append("No upgrades available within the selected ranges.\n"); }
    let result = cmdout::write(out);
    return if code && changed { 1 } else { result };
}
