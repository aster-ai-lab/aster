namespace sdk;
import std;
import json;
import aster_core;
import aster_skills;
import aster_packages;
import .sdk_governance;
import .sdk;
import .extensions;

// Only an embedding host can grant an MCP declaration. Neither prompt text
// nor model-generated arguments are routed to the registry.
fn add_mcp(app: Agent&, id: i64, declaration: const u8[:]) -> i64 {
    if !valid(app, id) || app.sessions[id].active || declaration.len > 1048576 { return -1; }
    let list = str("[", declaration, "]");
    var table: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let records, issue = json::parse(list, table, bytes);
    var peers: connector::Declaration[>..] = [];
    if issue.len > 0 || !connector::session(records, peers) || peers.len != 1 { return -1; }
    for peer in peers { return hostext::install(app.registries, id, app.workspace, peer); }
    return -1;
}

fn remove_mcp(app: Agent&, id: i64, name: const u8[:]) -> bool {
    if !valid(app, id) || app.sessions[id].active { return false; }
    return hostext::withdraw(app.registries, id, name);
}

fn mcps(app: const Agent&, id: i64) -> u8[>..] {
    if !valid(app, id) { return str(""); }
    var out = str("[");
    let registry = hostext::at(app.registries, id);
    for item, i in registry.offers {
        if i > 0 { out.push(','); }
        format(out, "{\"name\":", value::quoted(item.name)[..], ",\"tools\":", item.count, "}");
    }
    out.push(']');
    return out;
}

fn add_skill(app: Agent&, id: i64, markdown: const u8[:]) -> bool {
    if !valid(app, id) || app.sessions[id].active || markdown.len > 262144 { return false; }
    var doc = skill::Document { .. };
    if !skill::parse(markdown, "", doc) || doc.name[..] == skills::SELF_AWARENESS { return false; }
    return hostext::update_skills(app.registries, id, doc.name, markdown);
}

fn remove_skill(app: Agent&, id: i64, name: const u8[:]) -> bool {
    if !valid(app, id) || app.sessions[id].active { return false; }
    return hostext::update_skills(app.registries, id, name, "");
}

fn skill_names(app: const Agent&, id: i64) -> u8[>..] {
    if !valid(app, id) { return str(""); }
    var index = skills::Registry { .. };
    let run = make_run(app, id, "");
    skills::discover(run, index);
    var names = str("[");
    for item, i in index.entries {
        if i > 0 { names.push(','); }
        names.append(value::quoted(item.name));
    }
    names.push(']');
    return names;
}

// Replace all managed Runtime Task surfaces atomically. Existing skills and
// MCP servers stay attached. An empty array withdraws the runtime catalogue.
fn set_use_runtime_tasks(app: Agent&, id: i64, port: const packages::Endpoint&, snapshot: const u8[:],
                         definitions: const u8[:]) -> bool {
    if !governance_idle(app, id) || definitions.len > 1048576 { return false; }
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let list, err = json::parse(definitions, nodes, bytes);
    guard list else { return false; }
    if err.len > 0 || !value::is_array(list) { return false; }
    let registry = hostext::at(app.registries, id);
    var selected: packages::Projection[>..] = [];
    let current = app.sessions[id].package_context.binding;
    var borrowed: json::Node[>..] = [];
    var field: u8[>..] = [];
    let binding, problem = json::parse(if current.len == 0 { "null" } else { current[..] }, borrowed, field);
    if problem.len > 0 { return false; }
    json::each(list) { entry =>
        if selected.len >= 64 || !packages::project(port, snapshot, value::encode(entry), selected) { return false; }
        if current.len > 0 {
            let lifecycle = json::member(entry, "lifecycleIdentity");
            if value::text(binding, "capabilitySnapshotDigest") != snapshot ||
                value::text(binding, "packageId") != value::text(lifecycle, "packageId") ||
                value::number(binding, "lifecycleGeneration") != value::number(lifecycle, "generation") { return false; }
        }
    }
    let next = hostext::Registry { peers: registry.peers[..], offers: registry.offers[..], remote: registry.remote[..],
        documents: registry.documents[..], tasks: selected[..] };
    if hostext::surfaces(next).len > 262144 { return false; }
    hostext::replace(app.registries, id, next);
    return true;
}
