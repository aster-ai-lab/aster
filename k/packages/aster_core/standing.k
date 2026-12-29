// Freeze only the local instructions. Model keys, system text, live memory
// and the skill catalogue are not part of the stored standing material.
namespace standing;
import std;
import os;
import json;
import .effect_log;
import .engineering;
import .value;
import .turn;
import .catalog;
import .permission_rules;
import .config;

const DOMAIN = "aster.code.standing-context-admission.v1";

fn read(workspace: const u8[:], denies: const u8[:], result: u8[>..]&) -> bool {
    let file = config::join_path(workspace, "instructions.md");
    let kind = stat_kind(file, false);
    if kind == 0 || permissions::read_denied(denies, workspace, file) { return true; }
    if kind != 1 { return false; }
    let fd = os_reader::open(file);
    if fd == 0 { return false; }
    defer os_reader::close(fd);
    var bytes: u8[>..] = [];
    while bytes.len < 32768 {
        let n = os_reader::read(fd, bytes, 32768 - bytes.len);
        if n < 0 { return false; }
        if n == 0 { break; }
    }
    each_utf8(trim(bytes[..])) { cp => push_utf8(result, cp); }
    return result.len <= 32768;
}

fn names_for(mode: i64, remote: const u8[:], host: tools::HostFeatures, names: u8[>..]&) -> bool {
    let raw = str("[", tools::schemas(true, false, mode, remote, host)[..], "]");
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let list, err = json::parse(raw, nodes, buf);
    guard list else { return false; }
    if err.len != 0 { return false; }
    var indexed: u8[..256][>..] = [];
    json::each(list) { tool =>
        let name = value::text(tool, "name");
        if name.len == 0 || name.len > 256 { return false; }
        var entry: u8[..256] = "";
        entry.append(name);
        indexed.push(entry);
    }
    sort(indexed[..]) { a,b => compare(a[..], b[..]) < 0 }
    for name, i in indexed {
        if i > 0 { names.push(','); }
        json::format_string(names, name);
    }
    return true;
}

fn bind(log: effects::Journal&, workspace: const u8[:], denies: const u8[:], mode: i64, remote: const u8[:], host: tools::HostFeatures,
        limit: i64, text: u8[>..]&, durable: bool = true) -> bool {
    // A pre-existing log without a standing record keeps its original policy.
    if log.seq > 0 && log.context.len == 0 { return true; }
    if !read(workspace, denies, text) { return false; }
    let context = effects::digest(DOMAIN, str("{\"schema\":\"", DOMAIN, "\",\"instructions\":", value::quoted(text)[..], "}"));
    if log.context.len > 0 && log.context[..] != context[..] { return false; }
    var names: u8[>..] = [];
    if !names_for(mode, remote, host, names) { return false; }
    let digest = effects::digest(DOMAIN, str("{\"schema\":\"", DOMAIN, "\",\"context\":\"", context[..], "\",\"tools\":[", names[..],
        "],\"tool_rounds\":", limit, ",\"step_limit\":", limit, ",\"model_attempts\":11}"));
    if find(log.standing[..], digest[..]) == -1 {
        let key = if log.standing.len == 0 { "standing-context" } else { digest[..] };
        let payload = str("{\"digest\":\"", digest[..], "\",\"context\":\"", context[..], "\"}");
        if !effects::append(log, "aster.standing-context", key, "", payload, durable) { return false; }
    }
    return true;
}

fn bootstrap(directory: const u8[:], sid: const u8[:], workspace: const u8[:], denies: const u8[:], mode: i64, host: tools::HostFeatures, code: i64) -> bool {
    var log = effects::Journal { .. };
    if effects::open(log, directory, sid).len > 0 { return false; }
    defer effects::close(log);
    var text: u8[>..] = [];
    return log.seq == 0 && bind(log, workspace, denies, mode, "", host, 64, text, false) && engineering::admit(log, code, false);
}

fn admit(run: agent::Run&, log: effects::Journal&) -> bool {
    var text: u8[>..] = [];
    if !bind(log, run.workspace, run.denies, run.mode, run.remote, run.host, if run.unattended { 256 } else { 64 }, text) { return false; }
    run.instructions.append(text[..]);
    return true;
}
