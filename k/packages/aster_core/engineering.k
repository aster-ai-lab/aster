namespace engineering;
import std;
import json;
import .value;
import .effect_log;
import .policy_assets;

const SCHEMA = "aster.code.work-policy.v1";

fn selection(meta: json::Node?, fallback: i64) -> i64 {
    let item = json::member(meta, "asterEngineering");
    if !item { return fallback; }
    if !value::fields(item, " policy ") { return -1; }
    let name = value::text(item, "policy");
    if name == "none" { return 0; }
    for i in 4 { if name == str("engineering-v", i + 1)[..] { return i + 1; } }
    return -1;
}

fn definition(code: i64) -> u8[>..] {
    return str("{\"id\":\"engineering-v", code, "\",\"revision\":", if code == 1 { 2 } else { 1 },
        ",\"instructions\":", value::quoted(instructions(code))[..], "}");
}

fn digest(code: i64) -> u8[>..] {
    if code == 0 { return str(""); }
    return effects::digest(SCHEMA, str("[\"", SCHEMA, "\",", definition(code)[..], "]"));
}

fn hash_value(code: i64) -> u8[>..] {
    if code == 0 { return str("null"); }
    return value::quoted(digest(code));
}

fn admit(log: effects::Journal&, code: i64, durable: bool = true) -> bool {
    if code < 0 || code > 4 { return false; }
    if log.engineering.len != 0 { return digest(code)[..] == log.engineering[..]; }
    if code == 0 { return true; }
    let pinned = digest(code);
    let data = str("{\"schema\":\"", SCHEMA, "\",\"thread_id\":", value::quoted(log.subject)[..],
        ",\"policy\":", definition(code)[..], ",\"digest\":", value::quoted(pinned)[..], "}");
    if !effects::append(log, "aster.work-policy.admitted", "work-policy", "", data, durable) { return false; }
    log.engineering.append(pinned[..]);
    return true;
}
