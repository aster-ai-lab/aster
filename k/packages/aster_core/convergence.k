// Original execution guard. A summary must not replenish the allowance.
// Observe file identity as well as tool arguments to distinguish a changed
// input from repeated model reads of the same material.
namespace convergence;
import std;
import json;
import crypto;
import .workspace;
import .effect_workspace;
import .turn;
import .artifacts;
import .policy;

struct Read {
    fingerprint: u8[32],
    uses: i64 = 0,
    refusals: i64 = 0,
}

struct Visit {
    action: u8[32],
    after: u8[..71] = "",
}

root struct Progress {
    reads: Read[>..] = [],
    states: Visit[>..] = [],
    mutations: i64 = 0,
    refused: bool = false,
    previous: u8[..71] = "",
}

fn read_key(run: const agent::Run&, args: json::Node?, raw: const u8[:], p: Progress&) -> i64 {
    if run.client_read || artifacts::address(value::text(args, "file_path")) || p.reads.len >= 4096 { return -1; }
    var path: u8[>..] = [];
    var content: u8[>..] = [];
    if !tools::resolve_for(run, value::text(args, "file_path"), false, path, false, true) ||
        !store::read_bounded(path, 8388608, content) { return -1; }
    return observation_key(raw, content, p);
}

fn observation_key(raw: const u8[:], content: const u8[:], p: Progress&) -> i64 {
    if p.reads.len >= 4096 { return -1; }
    var sha = crypto::sha256_init();
    crypto::sha256_update(sha, raw);
    crypto::sha256_update(sha, "\0");
    crypto::sha256_update(sha, content);
    let id = crypto::sha256_final(sha);
    for item, i in p.reads { if item.fingerprint[..] == id[..] { return i; } }
    p.reads.push(Read { fingerprint: id, .. });
    return p.reads.len - 1;
}

fn update_read(p: Progress&, i: i64, ok: bool) {
    if i < 0 || !ok { return; }
    if p.reads[i].uses == 0 {
        for j in p.reads.len {
            if i != j && p.reads[j].uses > 0 { p.reads[j].refusals = 0; p.reads[j].uses = 1; }
        }
    }
    p.reads[i].uses++;
}

fn repeated_state(p: Progress&, name: const u8[:], raw: const u8[:], before: const effects::Snapshot&, after: const effects::Snapshot&) -> bool {
    if before.partial || after.partial { return false; }
    let from = effects::workspace_digest(before);
    let to = effects::workspace_digest(after);
    if from[..] == to[..] { return false; }
    p.mutations++;
    if p.previous.len != 0 && p.previous[..] != from[..] { p.states.clear(); }
    p.previous.clear();
    p.previous.append(to[..]);
    let signature = crypto::sha256(str(name, "\0", raw));
    var visit = Visit { action: signature, .. };
    visit.after.append(to[..]);
    p.states.push(visit);
    // Require four complete identical periods. A one-off external edit
    // invalidates the chain, while later periods are still checked.
    for period in 1..(p.states.len / 4 + 1) {
        var repeated = true;
        for offset in period * 3 {
            let at = p.states.len - 1 - offset;
            let a = p.states[at];
            let b = p.states[at - period];
            if a.action[..] != b.action[..] || a.after[..] != b.after[..] { repeated = false; break; }
        }
        if repeated { return true; }
    }
    return false;
}
