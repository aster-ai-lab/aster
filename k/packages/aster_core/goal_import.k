// The legacy file is a proposed objective only. It grants no tools and must
// match the same session, workspace, path and exact bytes again at admission.
namespace legacy;
import std;
import os;
import json;
import text.unicode;
import .config;
import .effect_log;
import .store;
import .goal_source;
import .goal_plan;
import .value;

const DOMAIN = "aster.code.goal-legacy-source.v1";
const SOURCE = ".aster/durable-goal.json";

struct Record {
    paused: bool = false,
    objective: u8[..4096] = "",
    identity: u8[..256] = "",
}

fn origin(source: json::Node?) -> u8[>..] {
    let identity = json::member(source, "identity");
    let hash = value::text(identity, "digest");
    let paused, ok = json::as_bool(json::member(source, "paused"));
    if !value::fields(source, " identity paused ") || !ok || !value::fields(identity, " schema domain digest ") ||
        value::text(identity, "schema") != scope::SCHEMA || value::text(identity, "domain") != DOMAIN ||
        !effects::valid_digest(hash) { return str(""); }
    return str("{\"identity\":", scope::identity(DOMAIN, hash)[..], ",\"paused\":", paused, "}");
}

fn load(sid: const u8[:], root: const u8[:], workspace: const u8[:], source: Record&) -> bool {
    let dir = config::join_path(root, ".aster");
    let path = config::join_path(dir, "durable-goal.json");
    var raw: u8[>..] = [];
    if stat_kind(dir, false) != 2 || !store::read_bounded(path, 65536, raw) || !unicode::valid_utf8(raw) { return false; }
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let entry, error = json::parse(raw, nodes, buf);
    let paused, ok = json::as_bool(json::member(entry, "paused"));
    let text = value::text(entry, "objective");
    if error.len > 0 || !value::fields(entry, " objective paused ") || !plan::valid(text, 4096) || !ok { return false; }
    let parts = str("[", value::quoted(sid)[..], ",", workspace, ",", value::quoted(SOURCE)[..], ",", value::quoted(raw)[..], "]");
    let identity = scope::derive(DOMAIN, parts);
    if identity.len == 0 || identity.len > source.identity.cap { return false; }
    source.objective.append(text);
    source.paused = paused;
    source.identity.append(identity[..]);
    return true;
}

fn matches(sid: const u8[:], root: const u8[:], workspace: const u8[:], params: json::Node?) -> bool {
    var record = Record { .. };
    if !load(sid, root, workspace, record) || value::text(json::member(params, "goal"), "description") != record.objective[..] { return false; }
    let bound = origin(json::member(params, "import_source"));
    return bound[..] == str("{\"identity\":", record.identity[..], ",\"paused\":", record.paused, "}")[..];
}
