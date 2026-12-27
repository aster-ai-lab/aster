// Embedded package CLI. Preserve the native argument vector for an
// explicitly selected executable before admitting the UTF-8 package language.
namespace usecmd;
import std;
import time;
import os;
import json;
import text.unicode;
import aster_json;
import aster_os;
import .command_output;
import .command_help;
import .use_catalog;
import .use_help;

const VERSION = "0.3.4";

fn run(start: i32) -> i32 {
    var first = start as i64;
    var command: u8[>..] = [];
    if first < arg_count() {
        arg(first, command);
        if command[..] == "--help" || command[..] == "-h" {
            return clihelp::show(grammar::child_index(grammar::COMMANDS[0], "use"), command[..] == "--help");
        }
        if command[..] == "--" {
            first++;
            command.clear();
            if first < arg_count() { arg(first, command); }
        }
    }
    var binary: u8[>..] = [];
    if env("ASTER_USE_BIN", binary) { return forward(binary, first); }
    var machine = false;
    var valid = true;
    var sub: u8[>..] = [];
    for i in first..arg_count() {
        var word: u8[>..] = [];
        arg(i, word);
        if !unicode::valid_utf8(word) { valid = false; }
        if word[..] == "--json" { machine = true; }
        if i == first + 1 { sub.append(word[..]); }
    }
    if !valid { return problem(machine, "use.cli.argument_encoding", "Package command arguments must be valid UTF-8."); }
    let name = command[..];
    if first >= arg_count() || name == "help" {
        return success(machine, usehelp::usage(), usehelp::commands());
    }
    if name == "version" || name == "--version" || name == "-V" {
        if !machine { return cmdout::write(str("aster-use ", VERSION, "\n")); }
        return pretty(str("{\"schemaVersion\":1,\"ok\":true,\"version\":\"", VERSION,
            "\",\"data\":{\"version\":\"", VERSION, "\"}}"));
    }
    if name == "capability" || (name == "extension" && (sub[..] == "watch" || sub[..] == "snapshot")) {
        return registry(name, sub, first + 2, machine);
    }
    if name == "component" && sub[..] == "status" {
        var id: u8[>..] = [];
        if first + 2 < arg_count() { arg(first + 2, id); }
        if id.len == 0 || starts_with(id, "-") { return problem(machine, "use.cli.invalid_usage", "component status requires an ID"); }
        if removed(id) { return retired(machine, id); }
        var view = usecatalog::View { .. };
        if !usecatalog::open(view, "status", id, VERSION) { return problem(machine, view.code, view.message); }
        if machine { return pretty(str("{\"schemaVersion\":1,\"ok\":true,\"component\":", view.json[..], "}")); }
        return success(false, view.human, view.json);
    }
    if name == "doctor" && removed(sub) { return retired(machine, sub); }
    if name == "capabilities" || name == "doctor" || (name == "component" && sub[..] == "list") ||
       (name == "extension" && (sub.len == 0 || sub[..] == "list")) {
        var view = usecatalog::View { .. };
        if !usecatalog::open(view, name, sub, VERSION) { return problem(machine, view.code, view.message); }
        return success(machine, view.human, view.json);
    }
    if removed(name) { return retired(machine, name); }
    if name == "component" && sub.len == 0 {
        return problem(machine, "use.cli.invalid_usage", "component requires list, status, install, upgrade, or uninstall");
    }
    if name == "plugin" || name == "registry" || name == "knowledge" {
        let group = if name == "plugin" { "Plugin Manager" } else { name };
        return problem(machine, "use.cli.invalid_usage", str("unknown ", group, " command '", sub[..], "'"));
    }
    return problem(machine, "use.route_unknown", str("Unknown Use route '", name, "'."),
        "Run 'aster use capabilities --json'.");
}

fn forward(binary: const u8[:], first: i64) -> i32 {
    if stat_kind(binary, true) != 1 { return cmdout::fail(str("ASTER_USE_BIN is not a file: ", binary)); }
    var executable: u8[>..] = [];
    if !realpath(binary, executable) { return cmdout::fail(str("failed to run ", binary)); }
    var argv = str(executable[..], "\0");
    for i in first..arg_count() {
        var word: u8[>..] = [];
        arg(i, word);
        argv.append(word[..]);
        argv.push(0);
    }
    argv.push(0);
    let status = duplex::inherit(argv, 1+arg_count()-first);
    if status < 0 { return cmdout::fail(str("failed to run ", binary)); }
    return status;
}

fn pretty(payload: const u8[:]) -> i32 {
    var nodes: json::Node[>..] = [];
    var pool: u8[>..] = [];
    let data, issue = json::parse(payload, nodes, pool);
    if issue.len > 0 { return cmdout::fail("write package command output"); }
    return cmdout::machine(data);
}

fn success(machine: bool, human: const u8[:], data: const u8[:]) -> i32 {
    if machine { return pretty(str("{\"schemaVersion\":1,\"ok\":true,\"data\":", data, "}")); }
    if human.len == 0 { return 0; }
    return cmdout::write(str(human, "\n"));
}

fn problem(machine: bool, code: const u8[:], message: const u8[:], suggestion: const u8[:] = "") -> i32 {
    if machine {
        var reply = str("{\"schemaVersion\":1,\"ok\":false,\"error\":{\"code\":", value::quoted(code),
            ",\"message\":", value::quoted(message));
        if suggestion.len > 0 { format(reply, ",\"suggestion\":", value::quoted(suggestion)); }
        reply.append(",\"details\":{}}}");
        pretty(reply);
    } else {
        write_stderr(str("aster-use: ", message, "\n"));
        if suggestion.len > 0 { write_stderr(str("suggestion: ", suggestion, "\n")); }
    }
    return 1;
}

fn removed(id: const u8[:]) -> bool {
    return id == "browser" || id == "ocr" || id == "box";
}

fn retired(machine: bool, id: const u8[:]) -> i32 {
    return problem(machine, "use.builtin_removed", str("Built-in route '", id, "' has been removed from aster-use."));
}

fn registry(name: const u8[:], action: const u8[:], first: i64, machine: bool) -> i32 {
    let watch = action == "watch";
    let unified = name == "capability";
    if !watch && action != "snapshot" {
        return problem(machine, "use.cli.invalid_usage", "capability requires snapshot or watch");
    }
    var timeout: i64 = 30000;
    var generation: i64 = 0;
    var revision: u8[>..] = [];
    var flags: u8[>..] = [];
    var next = first;
    while next < arg_count() {
        var flag: u8[>..] = [];
        arg(next, flag);
        next++;
        if contains(flag, 0) || find(flags, str(flag[..], "\0")) >= 0 {
            return problem(machine, "use.cli.invalid_usage", str("duplicate option ", flag[..]));
        }
        flags.append(flag[..]);
        flags.push(0);
        if flag[..] == "--json" { continue; }
        if !watch || next >= arg_count() || (flag[..] != "--timeout-ms" && flag[..] != "--after-generation" &&
           !(unified && flag[..] == "--after-revision")) {
            return problem(machine, "use.cli.invalid_usage", str("invalid option ", flag[..]));
        }
        var raw: u8[>..] = [];
        arg(next, raw);
        next++;
        if flag[..] == "--after-revision" {
            if raw.len == 0 || starts_with(raw, "--") { return problem(machine, "use.cli.invalid_usage", "invalid revision"); }
            revision.append(raw[..]);
        } else {
            let value, ok = parse_int(raw);
            if !ok || value < 0 { return problem(machine, "use.cli.invalid_usage", str("invalid value for ", flag[..])); }
            if flag[..] == "--timeout-ms" { timeout = value; }
            else { generation = value; }
        }
    }
    let start = time::monotonic_ns();
    loop {
        var view = usecatalog::View { .. };
        if !usecatalog::open(view, name, "snapshot", VERSION) { return problem(machine, view.code, view.message); }
        if !watch { return success(machine, view.human, view.json); }
        let changed = if revision.len > 0 { view.generation != generation || revision[..] != view.revision[..] }
            else { view.generation > generation };
        if changed {
            return success(machine, if unified { "The capability registry changed." } else { "The extension registry changed." },
                str("{\"changed\":true,", view.json[1..]));
        }
        let elapsed = (time::monotonic_ns() - start) / 1000000;
        if elapsed >= timeout { break; }
        sleep_ms(min(100, timeout - elapsed));
    }
    var reply = str("{\"changed\":false,\"afterGeneration\":", generation, ",\"timeoutMs\":", timeout);
    if unified {
        reply.append(",\"afterRevision\":");
        if revision.len == 0 { reply.append("null"); }
        else { json::format_string(reply, revision); }
    }
    reply.push('}');
    return success(machine, if unified { "The capability registry did not change." } else {
        "The extension registry did not change." }, reply);
}
