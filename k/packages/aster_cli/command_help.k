// The pager declares a custom root template. Other commands place the
// subcommand list before the positional and option sections.
namespace clihelp;
import std;
import os;
import aster_os;
import .command_tree;

fn spaces(out: u8[>..]&, count: i64) {
    for _ in count { out.push(' '); }
}

fn indent(out: u8[>..]&, text: const u8[:], width: i64) {
    for c, i in text {
        out.push(c);
        if c == '\n' && i + 1 < text.len { spaces(out, width); }
    }
}

fn names(out: u8[>..]&, list: const u8[:], prefix: const u8[:]) {
    if list.len == 0 { return; }
    out.append(if find(list, " ") < 0 { "[alias: " } else { "[aliases: " });
    var first = true;
    for name in split(list, ' ') {
        if !first { out.append(", "); }
        first = false;
        format(out, prefix, name);
    }
    out.push(']');
}

fn detailed(arg: grammar::Argument) -> bool {
    for i in arg.choices..arg.limit {
        let val = grammar::CHOICES[i];
        if !val.hidden && val.help.len > 0 { return true; }
    }
    return false;
}

fn has_detail(cmd: grammar::Command) -> bool {
    if cmd.detail.len > 0 { return true; }
    for i in cmd.first..cmd.end {
        let arg = grammar::option(i);
        if !arg.hidden && (arg.detail.len > 0 || detailed(arg)) { return true; }
    }
    return false;
}

fn specs(arg: grammar::Argument, long: bool) -> u8[>..] {
    var out: u8[>..] = [];
    let sep = if long { "\n" } else { " " };
    // Environment metadata never contains credential values.
    if arg.environment.len > 0 { format(out, "[env: ", arg.environment, "=]"); }
    if arg.fallback.len > 0 {
        if out.len > 0 { out.append(sep); }
        format(out, "[default: ", arg.fallback, "]");
    }
    if arg.aliases.len > 0 {
        if out.len > 0 { out.append(sep); }
        names(out, arg.aliases, "--");
    }
    if arg.short_aliases.len > 0 {
        if out.len > 0 { out.append(sep); }
        names(out, arg.short_aliases, "-");
    }
    if arg.choices < arg.limit && !(long && detailed(arg)) {
        if out.len > 0 { out.append(sep); }
        out.append("[possible values: ");
        var first = true;
        for i in arg.choices..arg.limit {
            let value = grammar::CHOICES[i];
            if value.hidden { continue; }
            if !first { out.append(", "); }
            first = false;
            out.append(value.name);
        }
        out.push(']');
    }
    return out;
}

fn choices(out: u8[>..]&, arg: grammar::Argument, width: i64) {
    var longest = 0;
    for i in arg.choices..arg.limit {
        let value = grammar::CHOICES[i];
        if !value.hidden { longest = max(longest, value.name.len); }
    }
    out.append("Possible values:");
    for i in arg.choices..arg.limit {
        let value = grammar::CHOICES[i];
        if value.hidden { continue; }
        out.push('\n');
        spaces(out, width);
        format(out, "- ", value.name);
        if value.help.len > 0 {
            out.append(": ");
            spaces(out, longest - value.name.len);
            indent(out, value.help, width + 2);
        }
    }
}

fn option_order(a: grammar::Argument, b: grammar::Argument) -> bool {
    if a.order != b.order { return a.order < b.order; }
    var lhs: u8[..2] = "";
    var rhs: u8[..2] = "";
    if a.short.len > 0 {
        let c = a.short[0];
        let upper = c >= 'A' && c <= 'Z';
        lhs.push(if upper { c + 32 } else { c });
        lhs.push(if upper { '1' } else { '0' });
    }
    if b.short.len > 0 {
        let c = b.short[0];
        let upper = c >= 'A' && c <= 'Z';
        rhs.push(if upper { c + 32 } else { c });
        rhs.push(if upper { '1' } else { '0' });
    }
    return compare(if lhs.len > 0 { lhs[..] } else { a.long },
                   if rhs.len > 0 { rhs[..] } else { b.long }) < 0;
}

fn section(out: u8[>..]&, cmd: grammar::Command, positional: bool, long: bool) {
    var indices: i64[>..] = [];
    var widest = 2;
    var help_width = 0;
    for i in cmd.first..cmd.end {
        let item = grammar::option(i);
        if item.hidden || item.positional != positional { continue; }
        indices.push(i);
        widest = max(widest, item.display.len + (if item.long.len > 0 { 4 } else { 0 }));
        help_width = max(help_width, item.help.len + specs(item, long).len);
    }
    if indices.len == 0 { return; }
    if !positional {
        sort(indices[..]) { a, b => option_order(grammar::option(a), grammar::option(b)) }
    }
    out.append(if positional { "\n\nArguments:" } else { "\n\nOptions:" });
    // clap's default terminal width is 100 without the wrap_help feature.
    let column = widest + 4;
    let stacked = long || (column <= 100 && column > 40 && help_width > 100 - column);
    let indent_width = if stacked { 10 } else { column };
    for i, n in indices {
        let arg = grammar::option(i);
        let extra = specs(arg, long);
        let help = if long && arg.detail.len > 0 { arg.detail } else { arg.help };
        if long && n != 0 { out.push('\n'); }
        out.append("\n  ");
        if arg.long.len > 0 {
            if arg.short.len > 0 { format(out, "-", arg.short, ", "); }
            else { out.append("    "); }
        }
        out.append(arg.display);
        if stacked { out.push('\n'); spaces(out, indent_width); }
        else { spaces(out, widest + 2 - arg.display.len - (if arg.long.len > 0 { 4 } else { 0 })); }
        indent(out, help, indent_width);
        let describe = long && detailed(arg);
        if describe {
            if help.len > 0 { out.append("\n\n"); spaces(out, indent_width); }
            choices(out, arg, indent_width);
        }
        if extra.len > 0 {
            if long && (help.len > 0 || describe) {
                out.push('\n'); spaces(out, indent_width);
                out.push('\n'); spaces(out, indent_width);
            } else if help.len > 0 { out.push(' '); }
            indent(out, extra, indent_width);
        }
    }
}

fn subcommands(out: u8[>..]&, cmd: grammar::Command) {
    var indices: i64[>..] = [];
    var width = 0;
    grammar::children(cmd) { sub =>
        if !sub.hidden {
            indices.push(sub.index);
            width = max(width, sub.name.len);
        }
    }
    if indices.len == 0 { return; }
    sort(indices[..]) { a, b =>
        let x = grammar::COMMANDS[a];
        let y = grammar::COMMANDS[b];
        if x.order != y.order { x.order < y.order } else { compare(x.name, y.name) < 0 }
    }
    out.append("\n\nCommands:");
    for i in indices {
        let child = grammar::COMMANDS[i];
        format(out, "\n  ", child.name);
        spaces(out, width + 2 - child.name.len);
        indent(out, child.about, width + 4);
        if child.aliases.len > 0 { out.push(' '); names(out, child.aliases, ""); }
    }
}

fn synopsis(out: u8[>..]&, cmd: grammar::Command) {
    out.append(cmd.path);
    if cmd.name == "help" { out.append(" [COMMAND]..."); return; }
    var options = false;
    for i in cmd.first..cmd.end {
        let arg = grammar::option(i);
        if !arg.positional && !arg.hidden && arg.id != "help" { options = true; break; }
    }
    if options { out.append(" [OPTIONS]"); }
    for i in cmd.first..cmd.end {
        let arg = grammar::option(i);
        if !arg.hidden && arg.positional { format(out, " ", arg.display); }
    }
    if cmd.exclusive { format(out, "\n       ", cmd.path, " <COMMAND>"); }
    else if cmd.next > cmd.index + 1 {
        out.append(if cmd.required { " <COMMAND>" } else { " [COMMAND]" });
    }
}

fn render(out: u8[>..]&, cmd: grammar::Command, verbose: bool) {
    let long = verbose && has_detail(cmd);
    if cmd.before.len > 0 { format(out, cmd.before, "\n\n"); }
    let about = if long && cmd.detail.len > 0 { cmd.detail } else { cmd.about };
    if about.len > 0 { format(out, about, "\n\n"); }
    out.append("Usage: ");
    synopsis(out, cmd);
    if cmd.name == "help" {
        out.append("\n\nArguments:\n  [COMMAND]...  Print help for the subcommand(s)\n");
        return;
    }
    if cmd.index != 0 { subcommands(out, cmd); }
    section(out, cmd, true, long);
    section(out, cmd, false, long);
    if cmd.index == 0 { subcommands(out, cmd); }
    if cmd.after.len > 0 { format(out, "\n\n", cmd.after); }
    out.push('\n');
}

fn show(index: i64, verbose: bool, missing: bool = false) -> i32 {
    if index < 0 { return 2; }
    var out: u8[>..] = [];
    render(out, grammar::COMMANDS[index], verbose);
    if missing { write_stderr(out); return 2; }
    if !duplex::prepare_output() { return 1; }
    return max(0, duplex::write_stream(out));
}

fn path(name: const u8[:], verbose: bool = true, missing: bool = false) -> i32 {
    var index = 0;
    if name.len > 0 {
        for word in split(name, ' ') {
            index = grammar::child_index(grammar::COMMANDS[index], word);
            if index < 0 { return 2; }
        }
    }
    return show(index, verbose, missing);
}

// Return -1 for unrelated invocations, leaving option parsing and validation
// to the owning command. A literal -- never starts a help request.
fn request() -> i32 {
    var index = 0;
    var verb = false;
    for i in 1..arg_count() {
        var token: u8[>..] = [];
        arg(i, token);
        let cmd = grammar::COMMANDS[index];
        if !verb && (token[..] == "--help" || token[..] == "-h") {
            return show(index, token[..] == "--help");
        }
        if !verb && token[..] == "help" && cmd.next > cmd.index + 1 {
            verb = true;
            continue;
        }
        let next = grammar::child_index(cmd, token);
        if next < 0 {
            if !verb { return -1; }
            var out = str("error: unrecognized subcommand '", token[..], "'\n\nUsage: ");
            synopsis(out, cmd);
            out.append("\n\nFor more information, try '--help'.\n");
            write_stderr(out);
            return 2;
        }
        index = next;
    }
    if verb { return show(index, true); }
    if grammar::COMMANDS[index].required { return show(index, false, true); }
    return -1;
}
