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
    let isolated = config::env_flag("ASTER_STRICT_ISOLATION");
    if isolated {
        // Do not let a tool override reintroduce a credential or account home
        // after the ACP boundary has selected strict isolation.
        for entry in split(overrides, 0) {
            if entry.len == 0 { continue; }
            let name, _, found = split_once(entry, '=');
            if !found || !config::strict_isolation_env_key(name) {
                out.append(entry);
                out.push(0);
            }
        }
    } else { out.append(overrides); }
    for key in ["PATH", "HOME", "TMPDIR", "LANG", "LC_ALL", "SYSTEMROOT", "USERPROFILE", "TEMP", "TMP"] {
        if isolated && config::strict_isolation_env_key(key) { continue; }
        var replaced = false;
        for entry in split(overrides, 0) {
            let name, _, found = split_once(entry, '=');
            if found && key == name { replaced = true; break; }
        }
        if replaced { continue; }
        var val: u8[>..] = [];
        if env(key, val) && !contains(val[..], 0) { format(out, key, "=", val[..], "\0"); }
    }
    if isolated {
        var root: u8[>..] = [];
        if !override_value(overrides, "ASTER_HOME", root) { env("ASTER_HOME", root); }
        if root.len > 0 && !contains(root[..], 0) {
            format(out, "HOME=", root[..], "\0USERPROFILE=", root[..], "\0");
        }
        format(out, "ASTER_STRICT_ISOLATION=1\0");
    }
    out.push(0);
    return out;
}

fn append_path_entry(path: u8[>..]&, entry: const u8[:], separator: u8) {
    if entry.len == 0 { return; }
    for existing in split(path[..], separator) {
        if existing[..] == entry { return; }
    }
    if path.len > 0 { path.push(separator); }
    path.append(entry);
}

fn augmented_path(out: u8[>..]&) {
    out.clear();
    var platform: u8[>..] = [];
    let windows = host_os(platform) && platform[..] == "windows";
    let separator: u8 = if windows { ';' } else { ':' };
    var configured: u8[>..] = [];
    if env("PATH", configured) { out.append(configured[..]); }
    var home: u8[>..] = [];
    if config::env_flag("ASTER_STRICT_ISOLATION") {
        env("ASTER_HOME", home);
    } else if !env("HOME", home) {
        env("USERPROFILE", home);
    }
    if home.len > 0 {
        for relative in [".local/bin", ".bun/bin", ".npm-global/bin", ".cargo/bin",
                         "AppData/Roaming/npm", "AppData/Local/pnpm"] {
            let dir = config::join_path(home[..], relative);
            append_path_entry(out, dir[..], separator);
        }
    }
    for dir in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] {
        append_path_entry(out, dir, separator);
    }
    if windows {
        for dir in ["C:/Program Files/nodejs", "C:/Program Files/Git/bin"] {
            append_path_entry(out, dir, separator);
        }
    }
}

fn override_path(overrides: const u8[:], out: u8[>..]&) -> bool {
    for entry in split(overrides, 0) {
        let name, value, found = split_once(entry, '=');
        if found && name == "PATH" {
            out.append(value);
            return true;
        }
    }
    return false;
}

fn resolve_executable(command: const u8[:], out: u8[>..]&, overrides: const u8[:] = "") -> bool {
    if command.len == 0 || contains(command, 0) { return false; }
    var platform: u8[>..] = [];
    if !host_os(platform) { return false; }
    let windows = platform[..] == "windows";
    if contains(command, '/') || (windows && (contains(command, '\\') || (command.len > 1 && command[1] == ':'))) {
        if !duplex::executable_file(command) { return false; }
        out.append(command);
        return true;
    }
    var search: u8[>..] = [];
    let explicit_path = override_path(overrides, search);
    if !explicit_path { augmented_path(search); }
    let separator: u8 = if windows { ';' } else { ':' };
    for dir in split(search[..], separator) {
        if dir.len == 0 { continue; }
        let candidate = config::join_path(dir, command);
        if duplex::executable_file(candidate) {
            out.append(candidate);
            return true;
        }
        if windows {
            for suffix in [".exe", ".cmd", ".bat", ".com"] {
                let file = str(candidate[..], suffix);
                if duplex::executable_file(file) {
                    out.append(file[..]);
                    return true;
                }
            }
        }
    }
    return false;
}

fn resolve_argv(argv: const u8[:], out: u8[>..]&, overrides: const u8[:] = "") -> bool {
    let end = find(argv, "\0");
    if end <= 0 || end + 1 >= argv.len { return false; }
    var executable: u8[>..] = [];
    if !resolve_executable(argv[..end], executable, overrides) { return false; }
    out.append(executable[..]);
    out.push(0);
    out.append(argv[end + 1..]);
    return true;
}

fn has_override(overrides: const u8[:], key: const u8[:]) -> bool {
    for entry in split(overrides, 0) {
        let name, _, found = split_once(entry, '=');
        if found && name == key { return true; }
    }
    return false;
}

fn override_value(overrides: const u8[:], key: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    for entry in split(overrides, 0) {
        let name, value, found = split_once(entry, '=');
        if found && name == key {
            out.append(value);
            return out.len > 0;
        }
    }
    return false;
}

fn environment_with_augmented_path(overrides: const u8[:] = "") -> u8[>..] {
    if has_override(overrides, "PATH") { return environment(overrides); }
    var path: u8[>..] = [];
    augmented_path(path);
    var merged: u8[>..] = [];
    if path.len > 0 { format(merged, "PATH=", path[..], "\0"); }
    merged.append(overrides);
    return environment(merged[..]);
}

const TIMED_OUT = -2;
const CANCELLED = -3;
const OUTPUT_LIMIT = -4;

fn run(argv: const u8[:], cwd: const u8[:], input: const u8[:], timeout: i64, limit: i64, cancel: sync::CancelToken,
       stdout: u8[>..]&, stderr: u8[>..]&, owner: i64 = -1, call_id: const u8[:] = "", overrides: const u8[:] = "",
       augment_path: bool = false) -> i64 {
    if timeout < 1 || timeout > 3600000 || limit < 1 || limit > 67108864 || argv.len == 0 || input.len == 0 { return -1; }
    if sync::cancel_token_is_canceled(cancel) { return CANCELLED; }
    var child = owned_child::Handle { .. };
    let child_env = if augment_path { environment_with_augmented_path(overrides) } else { environment(overrides) };
    if !owned_child::start(child, argv, cwd, child_env, input) { return -1; }
    defer { owned_child::close(child); }
    let began = clock_ns();
    var shown = 0;
    var sent = 0;
    var last = 0;
    loop {
        let mask = owned_child::poll(child, input, 5);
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
