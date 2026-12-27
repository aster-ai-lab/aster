// Inspect only locally installed Use packages. Read the published generation
// from the state root and validate each identity against its owned manifest.
namespace usecatalog;
import std;
import os;
import path;
import json;
import .update_command;
import crypto;
import text.unicode;
import aster_json;
import aster_os;
import aster_packages.identity;
import aster_core.acl;
import aster_core.store_files;
import aster_core.config_paths;

root struct View {
    code: u8[..128] = "use.extension.receipt_invalid",
    message: u8[>..] = [],
    human: u8[>..] = [],
    json: u8[>..] = [],
    host: u8[..64] = "",
    data: u8[>..] = [],
    generation: i64 = 0,
    revision: u8[>..] = [],
    count: i64 = 0,
    ready: i64 = 0,
}

root struct Manifest {
    requirement: u8[>..] = [],
    repository: u8[>..] = [],
    compatible: bool = true,
}

fn root(state: bool) -> u8[>..] {
    var base: u8[>..] = [];
    var location: u8[>..] = [];
    if env("ASTER_USE_HOME", base) { location = config::join_path(base, if state { "state" } else { "data" }); }
    else if env(if state { "ASTER_STATE_HOME" } else { "ASTER_DATA_HOME" }, base) {
        location = config::join_path(base, "use");
    } else {
        if !env(if state { "XDG_STATE_HOME" } else { "XDG_DATA_HOME" }, base) {
            var home: u8[>..] = [];
            if env("HOME", home) { base = config::join_path(home, if state { ".local/state" } else { ".local/share" }); }
            else if !env("LOCALAPPDATA", base) { return []; }
        }
        location = config::join_path(base, "aster/use");
    }
    if path::is_abs(location) { return str(location[..]); }
    var cwd_path: u8[>..] = [];
    if !cwd(cwd_path) { return []; }
    return config::join_path(cwd_path, location);
}

fn open(view: View&, route: const u8[:], sub: const u8[:], version: const u8[:]) -> bool {
    let state = root(true);
    view.data = root(false);
    if state.len == 0 || view.data.len == 0 {
        view.code = "use.paths.unavailable";
        view.message.append("ASTER_DATA_HOME is not set and no home directory is available.");
        return false;
    }
    view.host = version;
    let snapshot = config::join_path(state, "registry.json");
    var generation = 0;
    var snapshot_json: u8[>..] = [];
    if stat_kind(snapshot, false) != 0 {
        var raw: u8[>..] = [];
        var nodes: json::Node[>..] = [];
        var pool: u8[>..] = [];
        if !store::read_bounded(snapshot, 16777216, raw) { return invalid_registry(view); }
        let doc, issue = json::parse(raw, nodes, pool);
        generation = value::number(doc, "generation", -1);
        if issue.len > 0 || generation < 0 || value::number(doc, "schemaVersion") != 1 ||
           !value::is_array(json::member(doc, "routes")) { return invalid_registry(view); }
        value::write(snapshot_json, doc);
    } else { snapshot_json.append("{\"schemaVersion\":1,\"generation\":0,\"routes\":[]}"); }
    view.generation = generation;
    if route == "extension" && sub == "snapshot" {
        format(view.json, "{\"registry\":", snapshot_json[..], "}");
        format(view.human, "Extension registry generation ", generation, ".");
        return true;
    }
    if route == "capability" { view.json.push('['); }
    else if route == "capabilities" {
        view.human.append("Package surfaces: skill, okf, ui, mcp, tool");
        format(view.json, "{\"domains\":[],\"externalSurfaces\":[\"tool\",\"mcp\",\"okf\",\"skill\",\"ui\"],",
            "\"extensionRegistry\":{\"schemaVersion\":1,\"generation\":", generation,
            ",\"hotPlug\":true},\"extensions\":[");
    } else if route == "extension" { format(view.json, "{\"generation\":", generation, ",\"extensions\":["); }
    else if route == "component" { view.json.append("{\"components\":["); }
    else if route == "doctor" { view.json.append("{\"diagnostics\":["); }
    let folder = config::join_path(state, "extensions");
    if stat_kind(folder, false) != 0 && !installed(view, folder, route, sub) { return false; }
    if route == "capability" {
        view.json.push(']');
        crypto::sha256_hex(view.json, view.revision);
        let snapshot = str("{\"registry\":{\"schemaVersion\":2,\"generation\":", generation,
            ",\"revision\":", value::quoted(view.revision), ",\"capabilities\":", view.json[..], "}}");
        view.json = copy(snapshot);
        format(view.human, "Capability registry generation ", generation, " (", view.revision[..], ").");
        return true;
    }
    if route == "status" {
        if view.count == 1 { return true; }
        view.code = "use.component_unknown";
        format(view.message, "Unknown delegated component '", sub, "'.");
        return false;
    }
    view.json.append("]}");
    if route == "extension" && view.count == 0 { view.human.append("No external Use extensions are installed."); }
    if route == "doctor" {
        if sub.len > 0 && sub != "--json" && view.count == 0 {
            view.code = "use.domain_unknown";
            format(view.message, "Unknown domain '", sub, "'.");
            return false;
        }
        format(view.human, view.ready, "/", view.count, " domains ready");
    }
    return true;
}

fn invalid_registry(view: View&) -> bool {
    view.code = "use.extension.registry_invalid";
    view.message.append("Invalid extension registry snapshot.");
    return false;
}

fn installed(view: View&, folder: const u8[:], route: const u8[:], sub: const u8[:]) -> bool {
    var publishers: dirscan::Entry[>..] = [];
    if stat_kind(folder, false) != 2 || !dirscan::read(folder, publishers) || publishers.len > 10000 {
        return invalid_registry(view);
    }
    sort(publishers[..]) { a, b => compare(a.name, b.name) < 0 }
    var remaining = 10000;
    for publisher in publishers {
        if publisher.kind != 2 { continue; }
        let dir = config::join_path(folder, publisher.name);
        var entries: dirscan::Entry[>..] = [];
        if stat_kind(dir, false) != 2 || !dirscan::read(dir, entries) || entries.len > remaining { return invalid_registry(view); }
        remaining -= entries.len;
        sort(entries[..]) { a, b => compare(a.name, b.name) < 0 }
        for entry in entries {
            if !ends_with(entry.name, ".json") { continue; }
            let file = config::join_path(dir, entry.name);
            let id = str(publisher.name[..], "/", entry.name[..entry.name.len-5]);
            if !packages::valid_package(id) || !inspect(view, route, sub, file, id) {
                if view.message.len == 0 { format(view.message, "Invalid extension receipt '", file[..], "'."); }
                return false;
            }
        }
    }
    return true;
}

fn repository(input: acl::Scanner&, data: Manifest&) -> bool {
    var url: u8[>..] = [];
    var revision: u8[>..] = [];
    if data.repository.len != 0 { return false; }
    loop {
        let key = acl::next(input);
        if key.tag == '}' { break; }
        if acl::next(input).tag != '=' { return false; }
        let item = acl::next(input);
        if item.tag != 's' { return false; }
        if key.raw == "url" && url.len == 0 { if !acl::string_value(item, url) { return false; } }
        else if key.raw == "revision" && revision.len == 0 { if !acl::string_value(item, revision) { return false; } }
        else { return false; }
    }
    if !starts_with(url, "https://") || url.len <= 8 || contains(url, '@') || contains(url, '?') || contains(url, '#') { return false; }
    format(data.repository, "{\"url\":", value::quoted(url));
    if revision.len > 0 { format(data.repository, ",\"revision\":", value::quoted(revision)); }
    data.repository.push('}');
    return true;
}

fn manifest(file: const u8[:], receipt: json::Node?, host: const u8[:], data: Manifest&) -> bool {
    var raw: u8[>..] = [];
    var digest: u8[>..] = [];
    if !store::read_bounded(file, 4194304, raw) || !unicode::valid_utf8(raw) { return false; }
    crypto::sha256_hex(raw, digest);
    if digest[..] != value::text(receipt, "manifestSha256") { return false; }
    var input = acl::Scanner { source: raw[..], .. };
    var id: u8[>..] = [];
    if acl::next(input).raw != "extension" || !acl::string_value(acl::next(input), id) ||
       id[..] != value::text(receipt, "packageId") || acl::next(input).tag != '{' { return false; }
    var schema = false;
    var version = false;
    var route = false;
    loop {
        let key = acl::next(input);
        if key.tag == '}' { break; }
        if key.tag != 'w' { return false; }
        var next = acl::next(input);
        while next.tag == 's' { next = acl::next(input); }
        if next.tag == '{' {
            if key.raw == "repository" {
                if !repository(input, data) { return false; }
            } else if !acl::group(input, '{') { return false; }
            continue;
        }
        if next.tag != '=' { return false; }
        let token = acl::next(input);
        if token.tag == '[' || token.tag == '{' {
            if !acl::group(input, token.tag) { return false; }
            continue;
        }
        var field: u8[>..] = [];
        if !acl::string_value(token, field) { return false; }
        if key.raw == "schema_version" { if schema || field[..] != "3" { return false; } schema = true; }
        else if key.raw == "route" { if route || field[..] != value::text(receipt, "route") { return false; } route = true; }
        else if key.raw == "version" {
            if version || field[..] != value::text(receipt, "version") { return false; }
            version = true;
        } else if key.raw == "requires_use" {
            if data.requirement.len > 0 { return false; }
            data.compatible = supports(host, field);
            json::format_string(data.requirement, field);
        }
    }
    if data.requirement.len == 0 { data.requirement.append("null"); }
    if data.repository.len == 0 { data.repository.append("null"); }
    return schema && version && route && acl::next(input).tag == 0;
}

fn inspect(view: View&, action: const u8[:], sub: const u8[:], file: const u8[:], id: const u8[:]) -> bool {
    var raw: u8[>..] = [];
    if !store::read_bounded(file, 16777216, raw) { return false; }
    var nodes: json::Node[>..] = [];
    var pool: u8[>..] = [];
    let doc, issue = json::parse(raw, nodes, pool);
    if issue.len > 0 || value::number(doc, "schemaVersion") != 4 || value::text(doc, "packageId") != id ||
       value::text(doc, "componentId") != str("use/", id)[..] { return false; }
    let generation = value::number(doc, "lifecycleGeneration");
    let digest = value::text(doc, "packageSha256");
    if generation <= 0 || digest.len != 64 { return false; }
    for c in digest { if !ascii::is_digit(c) && (c < 'a' || c > 'f') { return false; } }
    let route = value::text(doc, "route");
    let version = value::text(doc, "version");
    let folder = value::text(doc, "packageRoot");
    let directory = config::join_path(config::join_path(view.data, "extensions"), id);
    let expected = config::join_path(directory, str("lifecycle-", generation, "-", digest));
    if folder != expected[..] || stat_kind(folder, false) != 2 || route.len == 0 || version.len == 0 { return false; }
    let trust = value::text(doc, "trust");
    if trust != "local-explicit" && trust != "release-bundle" && trust != "registry-tuf" { return false; }
    var meta = Manifest { .. };
    if !manifest(config::join_path(folder, "aster-use-extension.acl"), doc, view.host, meta) {
        view.code = "use.extension.receipt_mismatch";
        format(view.message, "Installed package '", id, "' does not match its receipt.");
        return false;
    }
    let enabled, present = json::as_bool(json::member(doc, "enabled"));
    let selected = json::member(doc, "selectedSurfaces");
    if !present || !value::is_array(selected) { return false; }
    var surfaces = str("[");
    guard selected else { return false; }
    for kind in ["tool", "mcp", "okf", "flow", "skill", "ui", "agent", "plugin"] {
        var found = false;
        json::each(selected) { row => if value::text(row, "kind") == kind { found = true; } }
        if !found { continue; }
        if surfaces.len > 1 { surfaces.push(','); }
        json::format_string(surfaces, kind);
    }
    surfaces.push(']');
    if (action == "status" || action == "doctor") && sub.len > 0 && sub != "--json" && sub != id && sub != route && sub != value::text(doc, "componentId") {
        return true;
    }
    let readiness = if !meta.compatible { "incompatible" } else if enabled { "ready" } else { "disabled" };
    if view.count != 0 { view.json.push(','); }
    if action == "capability" {
        let state = if !meta.compatible { "broken" } else if enabled { "ready" } else { "unknown" };
        format(view.json, "{\"id\":", value::quoted(value::text(doc, "componentId")), ",\"route\":", value::quoted(route),
            ",\"version\":", value::quoted(version), ",\"origin\":\"extension\",\"enabled\":", enabled && meta.compatible,
            ",\"readiness\":", value::quoted(state), ",\"packageRoot\":", value::quoted(folder),
            ",\"lifecycleGeneration\":", generation);
        if meta.requirement[..] != "null" { format(view.json, ",\"requiresUse\":", meta.requirement[..]); }
        if meta.repository[..] != "null" { format(view.json, ",\"repository\":", meta.repository[..]); }
        format(view.json, ",\"surfaces\":", surfaces[..], "}");
    } else if action == "capabilities" {
        format(view.json, "{\"id\":", value::quoted(id), ",\"route\":", value::quoted(route),
            ",\"version\":", value::quoted(version), ",\"requiresUse\":", meta.requirement[..],
            ",\"repository\":", meta.repository[..], ",\"enabled\":", enabled && meta.compatible,
            ",\"readiness\":", value::quoted(readiness), ",\"surfaces\":", surfaces[..], ",\"builtIn\":false}");
    } else if action == "doctor" {
        var message: u8[>..] = [];
        var suggestion: u8[>..] = [];
        if !meta.compatible {
            format(message, "Extension '", id, "' ", version, " is incompatible with Aster Use ", view.host[..], ".");
            suggestion.append("\"Install a compatible extension version or update Aster Use.\"");
        } else if enabled { format(message, "Extension '", id, "' is ready on route '", route, "'."); }
        else {
            format(message, "Extension '", id, "' is installed but disabled.");
            suggestion.append("\"Create and apply a reviewed enablement plan through the package manager.\"");
        }
        let status = if !meta.compatible { "broken" } else if enabled { "ready" } else { "unknown" };
        format(view.json, "{\"domain\":", value::quoted(route), ",\"readiness\":", value::quoted(status),
            ",\"provider\":", value::quoted(id), ",\"version\":", value::quoted(version),
            ",\"path\":", value::quoted(folder), ",\"message\":", value::quoted(message),
            ",\"suggestions\":[", suggestion[..], "]}");
    } else {
        if view.count > 0 { view.human.push('\n'); }
        let component = action == "component" || action == "status";
        if component {
            if action == "status" {
                format(view.human, "Extension '", id, "' is ", if enabled && meta.compatible { "enabled" } else { readiness },
                    " on route '", route, "'.");
            } else { format(view.human, "use/", id); }
            format(view.json, "{\"id\":", value::quoted(if starts_with(sub, "use/") { sub } else { id }),
                ",\"description\":", value::quoted(str("External Use domain on route '", route, "'.")),
                ",\"presence\":\"managed\",\"health\":", value::quoted(readiness));
        } else {
            format(view.human, id, "\t", route, "\t", version, "\t", if enabled && meta.compatible { "enabled" } else { readiness });
            format(view.json, "{\"packageId\":", value::quoted(id), ",\"componentId\":", value::quoted(value::text(doc, "componentId")),
                ",\"route\":", value::quoted(route));
        }
        format(view.json, ",\"version\":", value::quoted(version), ",\"requiresUse\":", meta.requirement[..], ",\"repository\":", meta.repository[..]);
        if !component { format(view.json, ",\"enabled\":", enabled, ",\"compatible\":", meta.compatible); }
        format(view.json, if component { ",\"path\":" } else { ",\"packageRoot\":" }, value::quoted(folder),
            ",\"packageSha256\":", value::quoted(digest));
        if component { format(view.json, ",\"route\":", value::quoted(route), ",\"enabled\":", enabled, ",\"compatible\":", meta.compatible); }
        format(view.json, ",\"surfaces\":", surfaces[..], ",\"trust\":", value::quoted(trust), ",\"registry\":");
        value::write(view.json, json::member(doc, "registry"));
        view.json.push('}');
    }
    view.count++;
    if enabled && meta.compatible { view.ready++; }
    return true;
}

// The package host has a stable three-component release version. Apply
// every comparator in the manifest to those numbers, including partial bounds.
fn supports(host: const u8[:], requirement: const u8[:]) -> bool {
    var current = pairupdate::Version { .. };
    if !pairupdate::version(host, current) || requirement.len == 0 { return false; }
    for raw in split(requirement, ',') {
        let clause = trim(raw);
        if clause == "*" { continue; }
        if clause.len == 0 { return false; }
        let first = clause[0];
        let width = if starts_with(clause, ">=") || starts_with(clause, "<=") { 2 }
            else if contains("<>=^~", first) { 1 } else { 0 };
        let operand = trim(clause[width..]);
        var requested = pairupdate::Version { .. };
        var precision = 0;
        var wildcard = false;
        for part in split(operand, '.') {
            if part == "*" || part == "x" || part == "X" { wildcard = true; continue; }
            let number, valid = parse_int(part);
            if precision >= 3 || !valid || number < 0 || wildcard { return false; }
            requested.numbers[precision] = number;
            precision++;
        }
        if precision == 0 { return false; }
        var cmp = 0;
        for i in precision {
            if current.numbers[i] != requested.numbers[i] {
                cmp = if current.numbers[i] < requested.numbers[i] { -1 } else { 1 };
                break;
            }
        }
        if first == '>' { if cmp < 0 || (cmp == 0 && width == 1) { return false; } }
        else if first == '<' { if cmp > 0 || (cmp == 0 && width == 1) { return false; } }
        else if first == '=' || wildcard { if cmp != 0 { return false; } }
        else {
            if cmp < 0 { return false; }
            var fixed = 1;
            if first == '~' { fixed = min(precision, 2); }
            else { while fixed < precision && requested.numbers[fixed-1] == 0 { fixed++; } }
            for i in fixed { if current.numbers[i] != requested.numbers[i] { return false; } }
        }
    }
    return true;
}
