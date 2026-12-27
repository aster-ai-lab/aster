namespace leadercmd;
import std;
import os;
import json;
import aster_json;
import aster_core.config_paths;
import aster_core.store_files;
import aster_os;
import .options;
import .command_args;
import .command_output;
import .leader_protocol;
import .worktree_command;

const TARGET = "wss://code.aster/ws/code-agent";

// In a terminal the leader connection is forwarded to the same ACP child.
fn forward() {
    let home = store::product_home();
    if !store::private_dir(home) { return; }
    let file = config::join_path(home, "leader-forward.log");
    let kind = stat_kind(file, false);
    if kind == 0 || kind == 1 { append_file(file, "leader connection forwarded to ACP child\n"); }
}
struct Candidate {
    suffix: u8[..1024] = "",
    live_suffix: u8[..1024] = "",
    lock: bool = false,
    socket: bool = false,
    recorded: i64 = -1,
    live: i64 = -1,
    peer: i64 = -1,
    state: leaderwire::State = .Stale,
    production: bool = false,
}

fn run(start: i32) -> i32 {
    var args = cmdargs::Args { .. };
    let result = cmdargs::parse(args, "leader", start);
    if result >= 0 { return result; }
    let command = grammar::COMMANDS[args.command].name;
    let machine = cmdargs::has(args, "json");
    let input = cmdargs::get(args, "pid");
    let pid = parse_pid(input);
    if cmdargs::has(args, "pid") && pid < 0 {
        let _, numeric = parse_int(input);
        var reason = str("invalid digit found in string");
        if numeric { reason = str(input, " is not in 0..=4294967295"); }
        write_stderr(str("error: invalid value '", input, "' for '--pid <PID>': ", reason[..], cli::MORE));
        return 2;
    }
    let home = store::product_home();
    var rows: Candidate[>..] = [];
    discover(home, rows);
    if command == "info" { return info(home, rows, pid, machine); }
    if command == "kill" { return kill(home, rows); }
    if rows.len == 0 && !machine { print("No leader candidates found."); return 0; }
    var out = str("[");
    for row in rows {
        if machine {
            if out.len > 1 { out.push(','); }
            descriptor(out, home, row);
            out.push('}');
        } else { display(home, row); }
    }
    if !machine { return 0; }
    out.append("]\n");
    return cmdout::write(out);
}

fn parse_pid(text: const u8[:]) -> i64 {
    if text.len == 0 { return -1; }
    let digits = if text[0] == '+' { text[1..] } else { text };
    if digits.len == 0 { return -1; }
    var result = 0;
    for b in digits {
        if b < '0' || b > '9' { return -1; }
        result = result * 10 + (b - '0');
        if result > 4294967295 { return -1; }
    }
    return result;
}

fn discover(home: const u8[:], rows: Candidate[>..]&) {
    var items: dirscan::Entry[>..] = [];
    if !dirscan::read(home, items) { return; }
    var entries: Candidate[>..] = [];
    var platform: u8[>..] = [];
    let pipes = host_os(platform) && platform[..] == "windows";
    for item in items {
        if item.kind == 2 || item.kind == 3 { continue; }
        let name = item.name[..];
        if name.len < 11 || !starts_with(name, "leader") { continue; }
        let lock = ends_with(name, ".lock");
        if !lock && !ends_with(name, ".sock") { continue; }
        var row = Candidate { lock: lock, socket: !lock, .. };
        row.suffix.append(name[6..name.len-5]);
        entries.push(row);
    }
    sort(entries[..]) { a, b => compare(a.suffix, b.suffix) < 0 }
    var i = 0;
    while i < entries.len {
        var row = entries[i];
        i++;
        if i < entries.len && entries[i].suffix[..] == row.suffix[..] {
            row.lock = true;
            row.socket = true;
            i++;
        }
        if row.lock {
            var raw: u8[>..] = [];
            if store::read_bounded(location(home, row, ".lock"), 65536, raw) {
                row.recorded = parse_pid(trim(raw[..]));
            }
        }
        row.production = row.suffix.len == 0;
        if pipes && row.lock { row.socket = true; }
        if row.socket {
            var reply = leaderwire::Reply { .. };
            row.state = leaderwire::query(location(home, row, ".sock"), true, reply);
            if row.state == .Reachable {
                row.live = reply.pid;
                row.peer = reply.peer;
                row.production = reply.suffix.len == 0;
                if reply.suffix.len <= row.live_suffix.cap { row.live_suffix.append(reply.suffix); }
            }
        }
        rows.push(row);
    }
}

fn location(home: const u8[:], row: const Candidate&, ending: const u8[:]) -> u8[>..] {
    return config::join_path(home, str("leader", row.suffix[..], ending));
}

fn state(row: const Candidate&) -> const u8[:] {
    match row.state {
        Reachable => { return "Reachable"; },
        Stale => { return "Stale"; },
        Unreachable => { return "Unreachable"; },
        UnsupportedProtocol => { return "UnsupportedProtocol"; },
    }
}

fn pid_text(pid: i64, empty: const u8[:] = "null") -> u8[>..] {
    if pid < 0 { return str(empty); }
    return str(pid);
}

fn display(home: const u8[:], row: const Candidate&) {
    let pid = pid_text(if row.live >= 0 { row.live } else { row.recorded }, "?");
    var path = str("?");
    if row.socket { path = location(home, row, ".sock"); }
    write_stderr(str("  PID ", pid[..], " (", state(row), ") -- ", worktreecmd::display(path)[..], "\n"));
}

fn descriptor(out: u8[>..]&, home: const u8[:], row: const Candidate&) {
    let pid = if row.live >= 0 { row.live } else { row.recorded };
    format(out, "{\"pid\":", pid_text(pid)[..], ",\"pidFromLock\":", pid_text(row.recorded)[..],
        ",\"pidLive\":", pid_text(row.live)[..], ",\"classification\":\"", state(row), "\",\"socketPath\":");
    if row.socket { json::format_string(out, location(home, row, ".sock")); } else { out.append("null"); }
    out.append(",\"lockPath\":");
    if row.lock { json::format_string(out, location(home, row, ".lock")); } else { out.append("null"); }
    out.append(",\"wsUrlSuffix\":");
    json::format_string(out, if row.live >= 0 { row.live_suffix[..] } else { row.suffix[..] });
}

fn info(home: const u8[:], rows: const Candidate[:], pid: i64, machine: bool) -> i32 {
    var selected = -1;
    var count = 0;
    var matched = false;
    var legacy = false;
    var offline = false;
    for i in rows.len {
        let row = rows[i];
        if pid < 0 && !row.production { continue; }
        if pid >= 0 && row.recorded != pid && row.live != pid { continue; }
        matched = true;
        if row.state == .Reachable { count++; selected = i; }
        if row.state == .UnsupportedProtocol { legacy = true; }
        if row.state == .Unreachable { offline = true; }
    }
    if pid >= 0 {
        if !matched { return cmdout::fail(str("no leader candidate found for pid ", pid)); }
        if count != 1 { return cmdout::fail(str("pid ", pid, " did not resolve to exactly one reachable leader candidate")); }
    } else {
        if count > 1 { return cmdout::fail(str("multiple leader candidates matched target ", TARGET)); }
        if count == 0 && legacy { return cmdout::fail(str("leader target for ", TARGET, " exists but does not support control_v1")); }
        if count == 0 && offline { return cmdout::fail(str("leader target for ", TARGET, " has an unreachable socket")); }
    }
    if selected < 0 { return cmdout::fail(str("no reachable leader found for target ", TARGET)); }
    let row = rows[selected];
    if pid >= 0 && row.live != pid {
        return cmdout::fail(str("leader pid verification failed: lock file recorded Some(", pid,
            "), live leader reported Some(", row.live, ")"));
    }
    var reply = leaderwire::Reply { .. };
    let status = leaderwire::query(location(home, row, ".sock"), false, reply);
    if reply.client_id < 0 || status == .Unreachable { return cmdout::fail("Connection closed"); }
    if status == .Reachable && (reply.pid != row.live || reply.peer != row.peer) {
        return cmdout::fail("Leader changed during query");
    }
    if machine {
        var out: u8[>..] = [];
        descriptor(out, home, row);
        format(out, ",\"clientId\":", reply.client_id);
        if status == .Reachable { format(out, ",\"info\":", reply.info[..]); }
        out.append("}\n");
        return cmdout::write(out);
    }
    if status == .Reachable { return cmdout::write(reply.text); }
    display(home, row);
    write_stderr("  (detailed info unavailable — leader does not advertise control capabilities)\n");
    return 0;
}

fn aster_process(pid: i64) -> bool {
    var image: u8[>..] = [];
    if !volume::signal_target(pid, image) { return false; }
    if image.len == 0 { return false; }
    for i in image.len { if image[i] >= 'A' && image[i] <= 'Z' { image[i] += 32; } }
    let name = if ends_with(image, ".exe") { image[..image.len-4] } else { image[..] };
    return name == "aster" || starts_with(name, "aster-") || starts_with(name, "aster_") ||
        name == "grok" || starts_with(name, "grok-") || starts_with(name, "grok_");
}

fn kill(home: const u8[:], rows: const Candidate[:]) -> i32 {
    if rows.len == 0 { write_stderr("No leader candidates found.\n"); return 0; }
    var killed = 0;
    var cleaned = 0;
    var skipped = 0;
    for row in rows {
        let pid = if row.live >= 0 { row.live } else { row.recorded };
        if row.state == .Stale && row.lock && pid > 1 && !volume::live(pid) {
            let file = location(home, row, ".lock");
            var raw: u8[>..] = [];
            if store::read_bounded(file, 65536, raw) && parse_pid(trim(raw)) == pid && os::delete_file(file) {
                cleaned++;
            } else { skipped++; }
            continue;
        }
        // A lock file alone does not identify a live process. Require the
        // socket peer PID, the control reply and any lock record to agree.
        if pid <= 1 || row.state != .Reachable || row.peer != pid ||
           (row.lock && row.recorded != pid) || !aster_process(pid) {
            write_stderr("  Skipping unverified leader candidate.\n");
            skipped++;
            continue;
        }
        write_stderr(str("  Killing leader PID ", pid, "\n"));
        if volume::signal_term(pid) { killed++; }
        else { skipped++; write_stderr(str("  warning: failed to terminate PID ", pid, "\n")); }
    }
    if skipped > 0 { return cmdout::fail(str("Could not verify or terminate ", skipped, " leader candidate(s)")); }
    if killed > 0 { write_stderr(str("Killed ", killed, " leader process(es).\n")); }
    else if cleaned > 0 {
        write_stderr(str("No live leader processes found (cleaned up ", cleaned, " stale lock(s)).\n"));
    } else { write_stderr("No live leader processes found.\n"); }
    return 0;
}
