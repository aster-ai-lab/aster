// Native ReconcileStore selection. The launcher owns the root and leases.
// ACP can only confirm the exact cursor, never nominate an executable.
namespace plugin;
import std;
import os;
import json;
import path;
import sync;
import binary;
import aster_os;
import .store;
import .config;
import .value;
import .connectors;
import .process;
import .plugin_content;

const SNAPSHOT = "selections/studio-installed-plugins/snapshot.json";

fn publication(scope: const Scope&, cursor: json::Node?, leases: u64[>..]&, surfaces: Surface[>..]&) -> bool {
    let key = value::text(cursor, "packageId");
    let folder = encoded(key);
    let generation = value::number(cursor, "generation");
    let revision = value::text(cursor, "revision");
    if folder.len == 0 || generation <= 0 || !valid_digest(revision) || !value::fields(cursor, " packageId generation revision ") { return false; }
    let root = scope.store_root[..];
    let package = str("packages/", folder[..]);
    let lock = str(package[..], "/leases/", generation, ".lock");
    let metadata = str(package[..], "/snapshot.json");
    let generation_dir = str(package[..], "/g/", generation);
    if !regular(root, metadata, false) || !regular(root, lock, false) || !regular(root, generation_dir, true) { return false; }
    let retained = filelock::acquire(config::join_path(root, lock), false);
    if retained == 0 { return false; }
    leases.push(retained);
    var data: u8[>..] = [];
    if !store::read_bounded(config::join_path(root, metadata), 4194304, data) { return false; }
    var tree: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let doc, problem = json::parse(data, tree, buf);
    let schema = value::text(doc, "schema");
    let owned = value::text(doc, "ownedDigest");
    if problem.len != 0 || !value::fields(doc, " schema packageId generation published surfaces ownedDigest ") ||
        !value::flag(doc, "published") || value::text(doc, "packageId") != key || value::number(doc, "generation") != generation ||
        (schema != "aster.use.package-reconcile.v2" && schema != "aster.use.package-reconcile.v3") ||
        (schema == "aster.use.package-reconcile.v3" && !valid_digest(owned)) ||
        (schema == "aster.use.package-reconcile.v2" && json::member(doc,"ownedDigest")) ||
        digest(value::encode(doc))[..] != revision { return false; }
    let list = json::member(doc, "surfaces");
    guard list else { return false; }
    if !value::is_array(list) { return false; }
    var seen: u8[>..] = [];
    json::each(list) { surface =>
        let kind = value::text(surface, "kind");
        let name = value::text(surface, "id");
        let entry = value::text(surface, "entry");
        let hash = value::text(surface, "contentSha256");
        let label = str(" ", kind, "/", name, " ");
        if !value::fields(surface, " kind id sha256 contentSha256 entry mcp ") || !segment(name) || name.len > 64 ||
            !ascii::is_alnum(name[0]) || !segment(kind) || find(" skill tool ui mcp flow agent plugin okf ", str(" ",kind," ")[..]) < 0 ||
            find(seen, label) >= 0 || surfaces.len >= 4096 || !valid_digest(value::text(surface,"sha256")) || !valid_digest(hash) { return false; }
        seen.append(label[..]);
        let directory = str(generation_dir[..], "/", kind, "/", name);
        let location = config::join_path(root, directory);
        if !regular(root, directory, true) || (entry.len > 0 && !regular(location, entry, false)) { return false; }
        if (kind == "tool" || kind == "mcp" || kind == "skill") && (kind != "mcp" || entry.len > 0) {
            let item = Surface { kind: kind, name: name, directory: location[..], entry: entry, hash: hash };
            if !valid_surface(scope, item) { return false; }
            for previous in surfaces { if previous.name == name && previous.kind == kind { return false; } }
            surfaces.push(copy(item));
        }
    }
    return true;
}

fn unchanged(scope: const Scope&) -> bool {
    if scope.handle == 0 { return true; }
    var receipt: u8[>..] = [];
    return regular(scope.store_root, SNAPSHOT, false) &&
        store::read_bounded(config::join_path(scope.store_root, SNAPSHOT), 65536, receipt) &&
        digest(receipt)[..] == scope.receipt && workspace_ok(scope, scope.workspace);
}

fn attach(root: const u8[:], requested: const u8[:], workspace: const u8[:], scope: Scope&,
          leases: u64[>..]&, surfaces: Surface[>..]&) -> bool {
    var local: u8[>..] = [];
    if stat_kind(root, false) != 2 || !realpath(root, local) || local.len > 3600 || !regular(local, ".reconcile.lock", false) { return false; }
    let writer = filelock::acquire(config::join_path(local, ".reconcile.lock"), true);
    if writer == 0 { return false; }
    defer filelock::release(writer);
    let handle = filelock::pin_directory(workspace);
    if handle == 0 { return false; }
    leases.push(handle);
    var bytes: u8[>..] = [];
    if !regular(local, SNAPSHOT, false) || !store::read_bounded(config::join_path(local, SNAPSHOT), 65536, bytes) { return false; }
    var doc: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let selection, err = json::parse(bytes, doc, buf);
    let generation = value::number(selection, "generation");
    if err.len != 0 || !value::fields(selection, " schema selectionId generation published packages ") ||
       value::text(selection, "schema") != SELECTION_SCHEMA || value::text(selection, "selectionId") != SELECTION ||
       !value::flag(selection, "published") || generation <= 0 { return false; }
    let list = json::member(selection, "packages");
    guard list else { return false; }
    if !value::is_array(list) { return false; }
    var count = 0;
    json::each(list) { _ => count++; }
    if count > 128 { return false; }
    if requested.len > 4096 || workspace.len > 4096 { return false; }
    scope.handle = handle;
    scope.generation = generation;
    scope.requested.append(requested);
    scope.workspace.append(workspace);
    scope.store_root.append(local[..]);
    scope.receipt.append(digest(bytes)[..]);
    var canonical: u8[>..] = [];
    for key in [SELECTION_SCHEMA, SELECTION] {
        binary::write_i64le(canonical, key.len);
        canonical.append(key);
    }
    binary::write_i64le(canonical, generation);
    canonical.push(1);
    binary::write_i64le(canonical, count);
    var prior: u8[>..] = [];
    json::each(list) { cursor =>
        let key = value::text(cursor, "packageId");
        if compare(key, prior[..]) <= 0 || !publication(scope, cursor, leases, surfaces) { return false; }
        binary::write_i64le(canonical, key.len);
        canonical.append(key);
        binary::write_i64le(canonical, value::number(cursor, "generation"));
        canonical.append(value::text(cursor, "revision"));
        prior.clear(); prior.append(key);
    }
    scope.revision.append(digest(canonical)[..]);
    return unchanged(scope);
}

fn matches(scope: const Scope&, items: const Surface[:], params: json::Node?) -> bool {
    let meta = json::member(params, "_meta");
    let selection = json::member(meta, "asterPluginSelection");
    if scope.handle == 0 { return !selection; }
    let legacy = json::member(meta, "asterTools");
    if legacy && (!value::is_array(legacy) || legacy.first) { return false; }
    let servers = json::member(params, "mcpServers");
    if servers {
        if !value::is_array(servers) { return false; }
        json::each(servers) { server =>
            for item in items { if item.kind == "mcp" && value::text(server, "name") == item.name { return false; } }
        }
    }
    return value::fields(selection, " selectionId generation revision ") && value::text(selection, "selectionId") == SELECTION &&
        value::number(selection, "generation") == scope.generation && value::text(selection, "revision") == scope.revision && unchanged(scope);
}

fn project_mcp(scope: const Scope&, item: const Surface&, declarations: connector::Declaration[>..]&) -> bool {
    if declarations.len >= 64 { return false; }
    for peer in declarations { if item.name == peer.name { return false; } }
    var raw: u8[>..] = [];
    if !store::read_bounded(config::join_path(item.directory,"server.json"), 1048576, raw) { return false; }
    var tree: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let root, err = json::parse(raw, tree, buf);
    if err.len > 0 || !value::fields(root, " type command args enabled tool_timeout_secs ") || value::text(root,"type") != "stdio" ||
        value::text(root,"command") != item.entry { return false; }
    let timeout = value::number(root,"tool_timeout_secs",60);
    if timeout < 1 || timeout > 3600 { return false; }
    let enabled, ok = json::as_bool(json::member(root,"enabled"));
    if !ok && json::member(root,"enabled") { return false; }
    let args = json::member(root, "args");
    if args && !value::is_array(args) { return false; }
    let declaration = connector::Declaration { name: item.name[..], command: config::join_path(item.directory,item.entry)[..],
        args: if args { value::encode(args)[..] } else { "[]" }, timeout: timeout, enabled: !ok || enabled, host: true,
        directory: item.directory[..], content: item.hash[..], binding: scope.handle };
    var argv: u8[>..] = [];
    if !connector::argv(declaration, argv) { return false; }
    declarations.push(copy(declaration));
    return true;
}

fn offer(items: const Surface[:], out: u8[>..]&) {
    for item in items {
        if item.kind != "tool" { continue; }
        if out.len > 0 { out.push(','); }
        format(out,"{\"name\":\"",item.name,"\",\"description\":\"Installed plugin tool ",item.name,
            ".\",\"parameters\":{\"type\":\"object\",\"additionalProperties\":true}}");
    }
}

fn execute(scope: const Scope&, workspace: const u8[:], item: const Surface&, raw: const u8[:], cancel: sync::CancelToken, out: u8[>..]&) -> bool {
    if raw.len > 65536 || !workspace_ok(scope, workspace) || !unchanged(scope) || !valid_surface(scope, item) {
        out.append("Native plugin is unavailable or its publication changed.");
        return false;
    }
    let executable = config::join_path(item.directory, item.entry);
    var stdout: u8[>..] = [];
    var stderr: u8[>..] = [];
    let code = process::run(str(executable[..], "\0\0"), path::dir(executable), raw, 5000, 1048576, cancel, stdout, stderr);
    if code < 0 || !workspace_ok(scope, workspace) || !valid_surface(scope, item) {
        out.append("Native plugin interrupted, expired or changed during execution.");
        return false;
    }
    let data = if code == 0 { stdout[..] } else { stderr[..] };
    if code > 0 { format(out, "Plugin exited ", code, ": "); }
    each_utf8(data[..min(65536, data.len)]) { ch => push_utf8(out, ch); }
    return code == 0;
}
