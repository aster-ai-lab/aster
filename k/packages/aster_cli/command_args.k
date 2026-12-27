// Local management commands use the same option definitions as --help.
namespace cmdargs;
import std;
import os;
import .options;
import .command_help;

struct Value {
    index: i64,
    first: i64,
    end: i64,
}

root struct Args {
    command: i64 = 0,
    entries: Value[>..] = [],
    bytes: u8[>..] = [],
}

fn has(args: const Args&, key: const u8[:]) -> bool {
    for v in args.entries { if grammar::option(v.index).id == key { return true; } }
    return false;
}

fn get(args: const Args&, key: const u8[:], fallback: const u8[:] = "") -> const u8[:] {
    for v in args.entries {
        if grammar::option(v.index).id == key { return args.bytes[v.first..v.end]; }
    }
    return fallback;
}

fn match_arg(args: const Args&, cmd: grammar::Command, key: const u8[:], flag: bool) -> i64 {
    for i in cmd.first..cmd.end {
        let spec = grammar::option(i);
        if spec.positional {
            if !flag && (spec.multiple || !has(args, spec.id)) { return i; }
        } else if flag {
            if starts_with(key, "--") {
                if cmd.path == "aster agent" && spec.id == "yolo" && key == "--always-approve" { return i; }
                if key.len > 2 && (spec.long == key[2..] || grammar::matches(spec.aliases, key[2..]) ||
                                  grammar::matches(spec.aliases, key)) { return i; }
            } else if key.len == 2 && (spec.short == key[1..] || grammar::matches(spec.short_aliases, key[1..])) { return i; }
        }
    }
    return -1;
}

fn selected(args: const Args&, cmd: grammar::Command) -> u8[>..] {
    var usage = str(cmd.path);
    for item in args.entries {
        if item.index < cmd.first || item.index >= cmd.end { continue; }
        let spec = grammar::option(item.index);
        if !spec.positional { format(usage, " ", spec.display); }
    }
    for i in cmd.first..cmd.end {
        let spec = grammar::option(i);
        if spec.positional && (spec.required || has(args, spec.id)) { format(usage, " ", spec.display); }
        if !spec.positional && spec.required && !has(args, spec.id) { format(usage, " ", spec.display); }
    }
    return usage;
}

fn conflicts(spec: grammar::Argument, other: grammar::Argument) -> bool {
    if spec.conflicts.len < 3 { return false; }
    let flags = spec.conflicts[1..spec.conflicts.len-1];
    return (other.long.len > 0 && grammar::matches(flags, str("--", other.long))) ||
        (other.short.len > 0 && grammar::matches(flags, str("-", other.short)));
}

fn parse(args: Args&, name: const u8[:], start: i32) -> i32 {
    args.command = grammar::child_index(grammar::COMMANDS[0], name);
    if args.command < 0 { return 2; }
    var global = cli::Global { .. };
    var next = start as i64;
    var literal = false;
    while next < arg_count() {
        var word: u8[>..] = [];
        arg(next, word);
        next++;
        let cmd = grammar::COMMANDS[args.command];
        var usage: u8[>..] = [];
        clihelp::synopsis(usage, cmd);
        // exec owns a trailing OsString vector. Everything after the program
        // belongs to the child, including help flags and additional "--".
        if (name == "exec" || cmd.name == "shim-exec") && has(args, "command") { literal = true; }
        if !literal {
            if word[..] == "--" { literal = true; continue; }
            if word[..] == "--help" || word[..] == "-h" { return clihelp::show(args.command, word[..] == "--help"); }
            let code = cli::global_option(global, word, next, usage, true);
            if code > 0 { return code; }
            if code == 0 { continue; }
            let child = grammar::child_index(cmd, word);
            if child >= 0 { args.command = child; continue; }
        }
        let flag = !literal && word.len > 1 && word[0] == '-';
        let equal = if flag { find(word, "=") } else { -1 };
        let key = if equal < 0 { word[..] } else { word[..equal] };
        let index = match_arg(args, cmd, key, flag);
        if index < 0 {
            if cmd.required && !flag {
                var reason = str("unrecognized subcommand '", key, "'");
                var best = -1;
                var score = 0.7;
                grammar::children(cmd) { child =>
                    let candidate = grammar::similarity(key, child.name);
                    if !child.hidden && candidate > score { best = child.index; score = candidate; }
                }
                if best >= 0 { format(reason, "\n\n  tip: a similar subcommand exists: '", grammar::COMMANDS[best].name, "'"); }
                return cli::argument_error(reason, usage);
            }
            var reason = str("unexpected argument '", key, "' found");
            if flag && starts_with(key, "--") {
                var best = -1;
                var score = 0.7;
                for i in cmd.first..cmd.end {
                    let spec = grammar::option(i);
                    if spec.long.len == 0 || spec.hidden { continue; }
                    let current = grammar::similarity(key[2..], spec.long);
                    if current > score { best = i; score = current; }
                }
                if best >= 0 {
                    let suggestion = grammar::option(best);
                    format(reason, "\n\n  tip: a similar argument exists: '--", suggestion.long, "'");
                    var hint = str(cmd.path, " ", suggestion.display);
                    for i in cmd.first..cmd.end {
                        let spec = grammar::option(i);
                        if spec.positional { format(hint, " ", spec.display); }
                    }
                    return cli::argument_error(reason, hint);
                }
            }
            if flag {
                for i in cmd.first..cmd.end {
                    if grammar::option(i).positional {
                        format(reason, "\n\n  tip: to pass '", key, "' as a value, use '-- ", key, "'");
                        break;
                    }
                }
                if args.entries.len > 0 { usage = selected(args, cmd); }
            }
            return cli::argument_error(reason, usage);
        }
        let spec = grammar::option(index);
        if !spec.multiple && has(args, spec.id) {
            return cli::argument_error(str("the argument '", spec.display, "' cannot be used multiple times"), usage);
        }
        for prev in args.entries {
            let other = grammar::option(prev.index);
            if name == "tool" && (cmd.name == "uninstall" || cmd.name == "install") { continue; }
            if conflicts(spec, other) || conflicts(other, spec) {
                let syntax: u8[>..] = if name == "exec" { selected(args, cmd) } else { str(cmd.path, " ", other.display) };
                return cli::argument_error(str("the argument '", other.display, "' cannot be used with '", spec.display, "'"), syntax);
            }
        }
        let first = args.bytes.len;
        if !flag { args.bytes.append(word[..]); }
        else if spec.maximum > 0 {
            if equal >= 0 { args.bytes.append(word[equal+1..]); }
            else {
                var input: u8[>..] = [];
                if next < arg_count() { arg(next, input); next++; }
                if input.len == 0 || (input.len > 1 && input[0] == '-') { return cli::missing(spec.display); }
                args.bytes.append(input[..]);
            }
        } else if equal >= 0 {
            return cli::argument_error(str("unexpected value '", word[equal+1..], "' for '", key, "' found; no more were expected"),
                str(cmd.path, " ", spec.display));
        }
        args.entries.push(Value { index: index, first: first, end: args.bytes.len });
    }
    let leaf = grammar::COMMANDS[args.command];
    if leaf.required { return clihelp::show(args.command, false, true); }
    var missing: u8[>..] = [];
    for i in leaf.first..leaf.end {
        let spec = grammar::option(i);
        if spec.required && !has(args, spec.id) { format(missing, "\n  ", spec.display); }
    }
    if missing.len > 0 {
        let usage = selected(args, leaf);
        return cli::argument_error(str("the following required arguments were not provided:", missing[..]), usage);
    }
    return -1;
}
