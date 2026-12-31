namespace hostext;
import std;
import sync;
import aster_core;
import aster_packages;

struct Publication {
    name: u8[],
    functions: u8[],
    count: i64,
}

struct Registry {
    peers: connector::Declaration[] = [],
    offers: Publication[] = [],
    remote: u8[] = "",
    documents: agent::InlineSkill[] = [],
    tasks: packages::Projection[] = [],
}

// Variable-sized registries are separate from the randomly indexed
// session handles. Only host registration replaces a registry.
fn at(all: const Registry[:], owner: i64) -> Registry {
    for reg, i in all { if i == owner { return copy(reg); } }
    return Registry { .. };
}

fn replace(all: Registry[>..]&, owner: i64, registry: const Registry&) {
    var records: Registry[>..] = [];
    for reg, i in all {
        if i == owner { records.push(copy(registry)); }
        else { records.push(copy(reg)); }
    }
    all.clear();
    for reg in records { all.push(copy(reg)); }
}

fn surfaces(registry: const Registry&) -> u8[>..] {
    var all = str(registry.remote);
    for task in registry.tasks {
        if all.len > 0 { all.push(','); }
        all.append(task.definition);
    }
    return all;
}

fn install(all: Registry[>..]&, owner: i64, workspace: const u8[:], peer: const connector::Declaration&) -> i64 {
    let registry = at(all, owner);
    if registry.peers.len >= 64 || !mcp::allowed(workspace, peer) { return -1; }
    for other in registry.peers {
        if peer.name == other.name || starts_with(peer.name, str(other.name, "__")) ||
           starts_with(other.name, str(peer.name, "__")) { return -1; }
    }
    let token = sync::cancel_token_new();
    if !sync::cancel_token_valid(token) { return -1; }
    defer sync::cancel_token_release(token);
    var functions: u8[>..] = [];
    var failure: u8[>..] = [];
    let count = mcp::discover_one(workspace, peer, token, functions, failure);
    if count < 0 || surfaces(registry).len + functions.len + 1 > 262144 { return -1; }
    var peers: connector::Declaration[>..] = [];
    var offers: Publication[>..] = [];
    for other in registry.peers { peers.push(copy(other)); }
    for item in registry.offers { offers.push(copy(item)); }
    peers.push(copy(peer));
    offers.push(Publication { name: peer.name[..], functions: functions[..], count: count });
    let separator = if registry.remote.len > 0 && functions.len > 0 { "," } else { "" };
    let remote = str(registry.remote, separator, functions[..]);
    replace(all, owner, Registry { peers: peers[..], offers: offers[..], remote: remote[..], documents: registry.documents[..], tasks: registry.tasks[..] });
    return count;
}

fn withdraw(all: Registry[>..]&, owner: i64, name: const u8[:]) -> bool {
    let registry = at(all, owner);
    var peers: connector::Declaration[>..] = [];
    var offers: Publication[>..] = [];
    var functions: u8[>..] = [];
    for peer in registry.peers { if peer.name != name { peers.push(copy(peer)); } }
    if peers.len == registry.peers.len { return false; }
    for item in registry.offers {
        if item.name == name { continue; }
        offers.push(copy(item));
        if item.functions.len == 0 { continue; }
        if functions.len > 0 { functions.push(','); }
        functions.append(item.functions);
    }
    replace(all, owner, Registry { peers: peers[..], offers: offers[..], remote: functions[..], documents: registry.documents[..], tasks: registry.tasks[..] });
    return true;
}

fn update_skills(all: Registry[>..]&, owner: i64, name: const u8[:], document: const u8[:]) -> bool {
    let registry = at(all, owner);
    var kept: agent::InlineSkill[>..] = [];
    var bytes = document.len;
    for record in registry.documents {
        if record.name == name { continue; }
        bytes += record.document.len;
        kept.push(copy(record));
    }
    if document.len > 0 {
        if bytes > 16777216 || kept.len >= 2048 { return false; }
        kept.push(agent::InlineSkill { name: name, document: document });
    } else if kept.len == registry.documents.len { return false; }
    replace(all, owner, Registry { peers: registry.peers[..], offers: registry.offers[..],
        remote: registry.remote[..], documents: kept[..], tasks: registry.tasks[..] });
    return true;
}
