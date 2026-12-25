namespace workers;
import std;
import text.unicode;

const READ_ONLY = 0;
const PLANNER = 1;
const IMPLEMENTER = 2;
const VERIFIER = 3;
const REVIEWER = 4;
const CUSTOM = 5;
const MAX_WORKERS = 32;

struct Spec {
    name: u8[..64],
    description: u8[..1024],
    kind: i64 = READ_ONLY,
    hidden: bool = false,
    prompt: u8[..4096] = "",
    max_steps: i64 = 0,
    permissions: u8[..4096] = "",
    denies: u8[..2048] = "",
    model: u8[..1281] = "",
}

struct Registration {
    owner: i64,
    worker: Spec,
}

fn builtin(name: const u8[:]) -> bool {
    return name == "general" || name == "explore" || name == "plan" || name == "review" ||
        name == "verification";
}

fn valid(spec: const Spec&, model: const u8[:]) -> bool {
    if spec.kind < READ_ONLY || spec.kind > CUSTOM || spec.name.len == 0 || builtin(spec.name) ||
       spec.name[..] == "skill" || !ascii::is_alnum(spec.name[0]) ||
       trim(spec.description[..]).len == 0 || !unicode::valid_utf8(spec.description) ||
       contains(spec.description[..], 0) || !unicode::valid_utf8(spec.prompt) || contains(spec.prompt[..], 0) ||
       spec.max_steps < 0 || spec.max_steps > 256 || (spec.model.len > 0 && spec.model[..] != model) { return false; }
    for c in spec.name { if !ascii::is_alnum(c) && c != '-' && c != '_' { return false; } }
    return true;
}

fn limit(spec: const Spec&) -> i64 {
    if spec.max_steps > 0 { return spec.max_steps; }
    if spec.kind == READ_ONLY { return 20; }
    if spec.kind == IMPLEMENTER { return 50; }
    if spec.kind == REVIEWER { return 25; }
    return 30;
}

fn index(definitions: const Spec[:], name: const u8[:], direct: bool) -> i64 {
    for spec, i in definitions {
        if spec.name[..] == name && (!spec.hidden || direct) { return i; }
    }
    return -1;
}

fn select(all: const Registration[:], owner: i64) -> Spec[>..] {
    var chosen: Spec[>..] = [];
    for row in all { if row.owner == owner { chosen.push(row.worker); } }
    return chosen;
}

fn remove(all: Registration[>..]&, owner: i64, name: const u8[:] = "") -> bool {
    var write = 0;
    for i in all.len {
        let row = all[i];
        if row.owner == owner && (name.len == 0 || row.worker.name[..] == name) { continue; }
        if write != i { all[write] = row; }
        write++;
    }
    let changed = write < all.len;
    while all.len > write { all.pop(); }
    return changed;
}
