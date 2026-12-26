// Each child owns a POSIX process group or Windows job. Commands receive
// finite input and a positive environment list, never the ACP pipe.
namespace process;
import std;
import aster_os;
import os;
import sync;
import .config;
import .turn;
import .render;
import .value;
import .policy;

fn delta(owner: i64, call_id: const u8[:], bytes: const u8[:]) {
    if bytes.len == 0 || call_id.len == 0 || owner < 0 { return; }
    var text: u8[>..] = [];
    each_utf8(bytes) { cp => push_utf8(text, cp); }
    let clipped = render::preview("bash", text);
    let body = value::quoted(clipped);
    let packet = str("{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":", value::quoted(call_id)[..],
        ",\"status\":\"in_progress\",\"rawOutput\":{\"type\":\"Bash\",\"total_bytes\":", clipped.len,
        ",\"output_delta\":", body[..], "},\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":", body[..], "}}]}");
    agent::post(agent::Event { kind: agent::UPDATE, owner: owner, data: packet[..], .. });
}

fn environment(overrides: const u8[:] = "") -> u8[>..] {
    var out: u8[>..] = [];
    out.append(overrides);
    for key in ["PATH", "HOME", "TMPDIR", "LANG", "LC_ALL", "SYSTEMROOT", "USERPROFILE", "TEMP", "TMP"] {
        var replaced = false;
        for entry in split(overrides, 0) {
            let name, _, found = split_once(entry, '=');
            if found && key == name { replaced = true; break; }
        }
        if replaced { continue; }
        var val: u8[>..] = [];
        if env(key, val) && !contains(val[..], 0) { format(out, key, "=", val[..], "\0"); }
    }
    out.push(0);
    return out;
}

const TIMED_OUT = -2;
const CANCELLED = -3;
const OUTPUT_LIMIT = -4;

fn run(argv: const u8[:], cwd: const u8[:], input: const u8[:], timeout: i64, limit: i64, cancel: sync::CancelToken,
       stdout: u8[>..]&, stderr: u8[>..]&, owner: i64 = -1, call_id: const u8[:] = "", overrides: const u8[:] = "") -> i64 {
    if timeout < 1 || timeout > 3600000 || limit < 1 || limit > 67108864 || argv.len == 0 || input.len == 0 { return -1; }
    if sync::cancel_token_is_canceled(cancel) { return CANCELLED; }
    var child = owned_child::Handle { .. };
    if !owned_child::start(child, argv, cwd, environment(overrides), input) { return -1; }
    defer { owned_child::close(child); }
    let began = clock_ns();
    var shown = 0;
    var sent = 0;
    var last = 0;
    loop {
        let mask = owned_child::poll(child, input, 20);
        let cancelled = sync::cancel_token_is_canceled(cancel);
        let expired = clock_ns() - began >= timeout * 1000000;
        if mask < 0 || cancelled || expired {
            let stopped = owned_child::stop(child);
            // Cleanup may receive a late cancellation. Preserve the cause
            // observed before stopping the child and draining its output.
            let status = policy::command_stop(cancelled, expired, mask >= 0 && stopped);
            if status == -1 { return -1; }
            // The deadline can expire after poll reports data but before
            // the normal read below. Preserve already written diagnostics.
            while stdout.len + stderr.len < limit {
                let a = owned_child::read_stream(child, false, stdout, min(32768, limit - stdout.len - stderr.len));
                let b = owned_child::read_stream(child, true, stderr, min(32768, limit - stdout.len - stderr.len));
                if a <= 0 && b <= 0 { break; }
            }
            return status;
        }
        let a = owned_child::read_stream(child, false, stdout, 32768);
        let b = owned_child::read_stream(child, true, stderr, 32768);
        if stdout.len + stderr.len > limit || a == -1 || b == -1 {
            if !owned_child::stop(child) { return -1; }
            if a == -1 || b == -1 { return -1; }
            return OUTPUT_LIMIT;
        }
        let final_chunk = mask & 4 != 0 && a <= 0 && b <= 0;
        if call_id.len > 0 && (final_chunk || clock_ns() - last >= 50000000 || stdout.len + stderr.len - shown - sent >= 8192) {
            delta(owner, call_id, stdout[shown..]);
            delta(owner, call_id, stderr[sent..]);
            shown = stdout.len;
            sent = stderr.len;
            last = clock_ns();
        }
        if final_chunk { break; }
    }
    return owned_child::wait(child);
}

fn command_line(command: const u8[:]) -> u8[>..] {
    var system: u8[>..] = [];
    host_os(system);
    var argv: u8[>..] = [];
    if system[..] == "windows" { argv.append("cmd.exe\0/d\0/s\0/c\0"); }
    else { argv.append("/bin/bash\0--noprofile\0--norc\0-c\0"); }
    argv.append(command);
    argv.append("\0\0");
    return argv;
}
