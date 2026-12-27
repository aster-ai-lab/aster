// Emit the five completion formats using the built-in command registry.
// Shell templates and ordering follow clap_complete 4.0.7 (MIT).
namespace completion;
import std;
import os;
import aster_os;
import .options;
import .command_help;
import .command_tree;

fn spellings<F>(arg: grammar::Argument, short: bool, aliases_first: bool = false) {
    let primary = if short { arg.short } else { arg.long };
    if primary.len == 0 { return; }
    if !aliases_first { F(primary); }
    let others = if short { arg.short_aliases } else { arg.aliases };
    if others.len > 0 {
        for other in split(others, ' ') { F(other); }
    }
    if aliases_first { F(primary); }
}

fn shell_options<F>(cmd: grammar::Command) {
    // Options taking values precede switches in clap's completion formats.
    for part in 2 {
        for index in cmd.first..cmd.end {
            let arg = grammar::ARGUMENTS[grammar::INDEX[index]];
            if !arg.positional && ((arg.maximum != 0) == (part == 0)) { F(arg); }
        }
    }
}

fn fish_text(out: u8[>..]&, text: const u8[:], choice: bool = false) {
    for c in text {
        if c == '\\' || c == '\'' || (choice && c == ',') { out.push('\\'); }
        out.push(c);
    }
}

fn fish_description(out: u8[>..]&, help: const u8[:]) {
    if help.len == 0 { return; }
    out.append(" -d '");
    fish_text(out, help);
    out.push('\'');
}

fn fish(out: u8[>..]&) {
    for cmd in grammar::COMMANDS {
        var prefix = str("complete -c ", grammar::COMMANDS[0].name, " -n \"");
        if cmd.depth == 0 { prefix.append("__fish_use_subcommand"); }
        else {
            let parts = split(cmd.path, ' ');
            for i in 1..parts.len {
                if i > 1 { prefix.append("; and "); }
                format(prefix, "__fish_seen_subcommand_from ", parts[i]);
            }
            grammar::children(cmd) { child =>
                format(prefix, "; and not __fish_seen_subcommand_from ", child.name);
            }
        }
        prefix.push('"');
        shell_options(cmd) { arg =>
            out.append(prefix);
            spellings(arg, true) { name => format(out, " -s ", name); }
            spellings(arg, false) { name => out.append(" -l "); fish_text(out, name); }
            fish_description(out, arg.help);
            if arg.maximum != 0 {
                out.append(" -r");
                if arg.limit > arg.choices {
                    out.append(" -f -a \"{");
                    var sep = false;
                    for j in arg.choices..arg.limit {
                        let choice = grammar::CHOICES[j];
                        if choice.hidden { continue; }
                        if sep { out.push(','); }
                        fish_text(out, choice.name, true);
                        out.push('\t');
                        fish_text(out, choice.help, true);
                        sep = true;
                    }
                    out.append("}\"");
                } else if arg.hint == "AnyPath" || arg.hint == "FilePath" || arg.hint == "ExecutablePath" {
                    out.append(" -F");
                } else if arg.hint == "DirPath" { out.append(" -f -a \"(__fish_complete_directories)\""); }
            }
            out.push('\n');
        }
        grammar::children(cmd) { child =>
            format(out, prefix[..], " -f -a \"", child.name, "\"");
            fish_description(out, child.about);
            out.push('\n');
        }
    }
}

fn candidate(out: u8[>..]&, powershell: bool, prefix: const u8[:], name: const u8[:], help: const u8[:]) {
    if powershell {
        format(out, "\n            [CompletionResult]::new('", prefix, name, "', '", name,
            "', [CompletionResultType]::", if prefix.len == 0 { "ParameterValue" } else { "ParameterName" }, ", '");
    } else { format(out, "\n            cand ", prefix, name, " '"); }
    let description = if help.len > 0 { help } else { name };
    for c in description {
        if c == '\'' { out.push(c); }
        out.push(c);
    }
    out.push('\'');
    if powershell { out.push(')'); }
}

fn menu(out: u8[>..]&, powershell: bool) {
    out.append(if powershell { POWERSHELL_START } else { ELVISH_START });
    for cmd in grammar::COMMANDS {
        out.append(if powershell { "\n        '" } else { "\n        &'" });
        for c in cmd.path { out.push(if c == ' ' { ';' } else { c }); }
        out.append(if powershell { "' {" } else { "'= {" });
        shell_options(cmd) { arg =>
            spellings(arg, true) { name => candidate(out, powershell, "-", name, arg.help); }
            spellings(arg, false) { name => candidate(out, powershell, "--", name, arg.help); }
        }
        grammar::children(cmd) { child => candidate(out, powershell, "", child.name, child.about); }
        if powershell { out.append("\n            break"); }
        out.append("\n        }");
    }
    out.append(if powershell { POWERSHELL_END } else { ELVISH_END });
}

struct BashCase {
    index: i64,
    name: const u8[:],
}

fn bash_path(path: const u8[:], hyphens: bool = true) -> u8[>..] {
    var text: u8[>..] = [];
    for c in path {
        if c == ' ' || (hyphens && c == '-') { text.append("__"); }
        else { text.push(c); }
    }
    return text;
}

fn bash_values(out: u8[>..]&, name: const u8[:], arg: grammar::Argument) {
    format(out, "\n                ", name, ")\n                    COMPREPLY=($(compgen ");
    if arg.limit == arg.choices { out.append("-f "); }
    else {
        out.append("-W \"");
        var sep = false;
        for j in arg.choices..arg.limit {
            let value = grammar::CHOICES[j];
            if !value.hidden {
                if sep { out.push(' '); }
                out.append(value.name);
                sep = true;
            }
        }
        out.append("\" -- ");
    }
    out.append("\"${cur}\"))\n                    return 0\n                    ;;");
}

fn bash_word(out: u8[>..]&, start: i64, word: const u8[:], prefix: const u8[:] = "") {
    if out.len > start { out.push(' '); }
    format(out, prefix, word);
}

fn bash_options(out: u8[>..]&, cmd: grammar::Command) {
    format(out, "\n        ", bash_path(cmd.path)[..], ")\n            opts=\"");
    let start = out.len;
    for part in 2 {
        for j in cmd.first..cmd.end {
            let arg = grammar::ARGUMENTS[grammar::INDEX[j]];
            if arg.positional { continue; }
            spellings(arg, part == 0, true) { name =>
                bash_word(out, start, name, if part == 0 { "-" } else { "--" });
            }
        }
    }
    for j in cmd.first..cmd.end {
        let arg = grammar::ARGUMENTS[grammar::INDEX[j]];
        if arg.positional {
            if arg.limit == arg.choices { bash_word(out, start, arg.display); }
            for k in arg.choices..arg.limit { bash_word(out, start, grammar::CHOICES[k].name); }
        }
    }
    grammar::children(cmd) { child => bash_word(out, start, child.name); }
    format(out, "\"\n            if [[ ${cur} == -* || ${COMP_CWORD} -eq ", cmd.depth + 1, " ]] ; then\n");
    out.append("""
                COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
                return 0
            fi
            case "${prev}" in
""");
    for j in cmd.first..cmd.end {
        let arg = grammar::ARGUMENTS[grammar::INDEX[j]];
        if !arg.positional && arg.maximum != 0 {
            spellings(arg, false) { name => bash_values(out, str("--", name), arg); }
            spellings(arg, true) { name => bash_values(out, str("-", name), arg); }
        }
    }
    out.append("\n");
    out.append("""
                *)
                    COMPREPLY=()
                    ;;
            esac
            COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            return 0
            ;;
""");
}

fn bash(out: u8[>..]&) {
    out.append("""
_aster() {
    local i cur prev opts cmds
    COMPREPLY=()
    cur="${COMP_WORDS[COMP_CWORD]}"
    prev="${COMP_WORDS[COMP_CWORD-1]}"
    cmd=""
    opts=""

    for i in ${COMP_WORDS[@]}
    do
        case "${cmd},${i}" in
            ",$1")
                cmd="aster"
                ;;
""");
    var cases: BashCase[>..] = [];
    var names: i64[>..] = [];
    for cmd, i in grammar::COMMANDS {
        names.push(i);
        if i > 0 {
            cases.push(BashCase { index: i, name: cmd.name });
            if cmd.aliases.len > 0 {
                for name in split(cmd.aliases, ' ') { cases.push(BashCase { index: i, name: name }); }
            }
        }
    }
    sort(cases[..]) { a, b =>
        let lhs = grammar::COMMANDS[a.index].parent;
        let rhs = grammar::COMMANDS[b.index].parent;
        if lhs == rhs { compare(a.name, b.name) < 0 }
        else { compare(bash_path(grammar::COMMANDS[lhs].path), bash_path(grammar::COMMANDS[rhs].path)) < 0 }
    }
    for item in cases {
        let cmd = grammar::COMMANDS[item.index];
        format(out, "\n            ", bash_path(grammar::COMMANDS[cmd.parent].path)[..], ",", item.name,
            ")\n                cmd=\"", bash_path(cmd.path)[..], "\"\n                ;;");
    }
    out.append("\n            *)\n                ;;\n        esac\n    done\n\n    case \"${cmd}\" in");
    sort(names[..]) { a, b =>
        compare(bash_path(grammar::COMMANDS[a].path, false), bash_path(grammar::COMMANDS[b].path, false)) < 0
    }
    for i in names { bash_options(out, grammar::COMMANDS[i]); }
    out.append("\n    esac\n}\n\ncomplete -F _aster -o bashdefault -o default aster\n");
}

// MIT license for the adapted clap_complete shell templates.
const LICENSE = """
The MIT License (MIT)

Copyright (c) 2015-2022 Kevin B. Knapp and Clap Contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

""";

const ELVISH_START = """

use builtin;
use str;

set edit:completion:arg-completer[aster] = {|@words|
    fn spaces {|n|
        builtin:repeat $n ' ' | str:join ''
    }
    fn cand {|text desc|
        edit:complex-candidate $text &display=$text' '(spaces (- 14 (wcswidth $text)))$desc
    }
    var command = 'aster'
    for word $words[1..-1] {
        if (str:has-prefix $word '-') {
            break
        }
        set command = $command';'$word
    }
    var completions = [
""";

const ELVISH_END = """

    ]
    $completions[$command]
}

""";

const POWERSHELL_START = """

using namespace System.Management.Automation
using namespace System.Management.Automation.Language

Register-ArgumentCompleter -Native -CommandName 'aster' -ScriptBlock {
    param($wordToComplete, $commandAst, $cursorPosition)

    $commandElements = $commandAst.CommandElements
    $command = @(
        'aster'
        for ($i = 1; $i -lt $commandElements.Count; $i++) {
            $element = $commandElements[$i]
            if ($element -isnot [StringConstantExpressionAst] -or
                $element.StringConstantType -ne [StringConstantType]::BareWord -or
                $element.Value.StartsWith('-') -or
                $element.Value -eq $wordToComplete) {
                break
        }
        $element.Value
    }) -join ';'

    $completions = @(switch ($command) {
""";

const POWERSHELL_END = """

    })

    $completions.Where{ $_.CompletionText -like "$wordToComplete*" } |
        Sort-Object -Property ListItemText
}

""";

fn zsh_text(out: u8[>..]&, text: const u8[:], positional: bool = false, value: bool = false) {
    for c in text {
        if c == '\'' { out.append("'\\''"); continue; }
        let escape = if value { c == ' ' || c == '(' || c == ')' }
                     else { c == '[' || c == ']' || (positional && c == ':') };
        if escape || (!positional && c == '\\') { out.push('\\'); }
        out.push(c);
    }
}

fn zsh_choices(out: u8[>..]&, arg: grammar::Argument) {
    if arg.choices == arg.limit {
        if arg.hint == "FilePath" || arg.hint == "AnyPath" { out.append("_files"); }
        else if arg.hint == "DirPath" { out.append("_files -/"); }
        else if !arg.positional { out.push(' '); }
        return;
    }
    var tooltip = false;
    for i in arg.choices..arg.limit {
        let choice = grammar::CHOICES[i];
        if !choice.hidden && choice.help.len > 0 { tooltip = true; break; }
    }
    out.append(if tooltip { "((" } else { "(" });
    var first = true;
    for i in arg.choices..arg.limit {
        let choice = grammar::CHOICES[i];
        if choice.hidden { continue; }
        if !first { out.push(if tooltip { '\n' } else { ' ' }); }
        first = false;
        if tooltip {
            zsh_text(out, choice.name, false, true);
            out.append("\\:\"");
            zsh_text(out, choice.help);
            out.push('"');
        } else { out.append(choice.name); }
    }
    out.append(if tooltip { "))" } else { ")" });
}

fn zsh_args(out: u8[>..]&, cmd: grammar::Command) -> i64 {
    out.append("_arguments \"${_arguments_options[@]}\" \\");
    shell_options(cmd) { arg =>
        for part in 2 {
            let short = part == 0;
            spellings(arg, short) { name =>
                out.append("\n'");
                out.append(arg.conflicts);
                if arg.multiple { out.push('*'); }
                format(out, if short { "-" } else { "--" }, name);
                if arg.maximum != 0 { out.push(if short { '+' } else { '=' }); }
                out.push('[');
                zsh_text(out, arg.help);
                out.push(']');
                for _ in arg.minimum {
                    format(out, ":", if arg.value_name.len == 0 { " " } else { arg.value_name }, ":");
                    zsh_choices(out, arg);
                }
                out.append("' \\");
            }
        }
    }
    // Free-form prompts are not a zsh completion slot. The root subcommand
    // must be word 1 even though clap declares an optional prompt.
    var pos = 1;
    for i in cmd.first..cmd.end {
        let arg = grammar::ARGUMENTS[grammar::INDEX[i]];
        if !arg.positional || (cmd.index == 0 && arg.id == "prompt") { continue; }
        pos++;
        out.append("\n'");
        if arg.maximum > 1 || arg.maximum < 0 { out.append("*:"); }
        else if !arg.required { out.push(':'); }
        format(out, ":", arg.id);
        if arg.help.len > 0 { out.append(" -- "); zsh_text(out, arg.help, true); }
        out.push(':');
        zsh_choices(out, arg);
        out.append("' \\");
    }
    if cmd.next > cmd.index + 1 {
        format(out, "\n\":: :_", bash_path(cmd.path, false)[..], "_commands\" \\\n\"*::: :->", cmd.name, "\" \\");
    }
    out.append("\n&& ret=0");
    return pos;
}

recursive fn zsh_command(out: u8[>..]&, cmd: grammar::Command) {
    let pos = zsh_args(out, cmd);
    if cmd.next == cmd.index + 1 { return; }
    if cmd.index != 0 { out.push('\n'); }
    format(out, "\n    case $state in\n    (", cmd.name, ")\n        words=($line[", pos, "] \"${words[@]}\")",
        "\n        (( CURRENT += 1 ))\n        curcontext=\"${curcontext%:*:*}:");
    for c in cmd.path { out.push(if c == ' ' { '-' } else { c }); }
    format(out, "-command-$line[", pos, "]:\"\n        case $line[", pos, "] in\n            ");
    grammar::children(cmd) { child =>
        format(out, "(", child.name, ")\n");
        zsh_command(out, child);
        out.append("\n;;\n");
    }
    out.append("        esac\n    ;;\nesac");
}

fn zsh_about(out: u8[>..]&, name: const u8[:], about: const u8[:]) {
    format(out, "\n'", name, ":");
    zsh_text(out, about);
    out.append("' \\");
}

fn zsh_descriptions(out: u8[>..]&, cmd: grammar::Command) {
    let path = bash_path(cmd.path, false);
    format(out, "\n(( $+functions[_", path[..], "_commands] )) ||\n_", path[..],
        "_commands() {\n    local commands; commands=(");
    grammar::children(cmd) { child =>
        zsh_about(out, child.name, child.about);
        if child.aliases.len > 0 {
            for name in split(child.aliases, ' ') { zsh_about(out, name, child.about); }
        }
    }
    if cmd.next > cmd.index + 1 { out.append("\n    "); }
    format(out, ")\n    _describe -t commands '", cmd.path, " commands' commands \"$@\"\n}");
}

fn zsh(out: u8[>..]&) {
    out.append("""
#compdef aster

autoload -U is-at-least

_aster() {
    typeset -A opt_args
    typeset -a _arguments_options
    local ret=1

    if is-at-least 5.2; then
        _arguments_options=(-s -S -C)
    else
        _arguments_options=(-s -C)
    fi

    local context curcontext="$curcontext" state line
""");
    out.append("\n    ");
    zsh_command(out, grammar::COMMANDS[0]);
    out.append("\n}\n");
    zsh_descriptions(out, grammar::COMMANDS[0]);
    var indices: i64[>..] = [];
    for i in 1..grammar::COMMANDS.len { indices.push(i); }
    sort(indices[..]) { a, b =>
        let lhs = grammar::COMMANDS[a];
        let rhs = grammar::COMMANDS[b];
        if lhs.name == rhs.name { compare(lhs.path, rhs.path) < 0 }
        else { compare(lhs.name, rhs.name) < 0 }
    }
    for index in indices { zsh_descriptions(out, grammar::COMMANDS[index]); }
    out.append("\n\n_aster \"$@\"\n");
}

const USAGE = "aster completions [OPTIONS] <SHELL>";

fn invalid_shell(input: const u8[:]) -> i32 {
    var text = str("error: invalid value '", input, "' for '<SHELL>'\n",
        "  [possible values: bash, elvish, fish, powershell, zsh]");
    var best: const u8[:] = "";
    var highest = 0.7;
    for name in ["bash", "elvish", "fish", "powershell", "zsh"] {
        let score = grammar::similarity(input, name);
        if score > highest { highest = score; best = name; }
    }
    if best.len > 0 { format(text, "\n\n  tip: a similar value exists: '", best, "'"); }
    text.append(cli::MORE);
    write_stderr(text);
    return 2;
}

fn run(start: i32) -> i32 {
    var i = start as i64;
    var shell: u8[>..] = [];
    var global = cli::Global { .. };
    var literal = false;
    while i < arg_count() {
        var token: u8[>..] = [];
        arg(i, token);
        i++;
        if !literal {
            if token[..] == "--" { literal = true; continue; }
            if token[..] == "-h" || token[..] == "--help" { return clihelp::path("completions"); }
            let code = cli::global_option(global, token, i, USAGE, true);
            if code >= 0 {
                if code != 0 { return code; }
                continue;
            }
            if token.len > 1 && token[0] == '-' {
                let label = if token[1] == '-' { token[..] } else { token[..2] };
                return cli::argument_error(str("unexpected argument '", label, "' found\n\n  tip: to pass '",
                    label, "' as a value, use '-- ", label, "'"), USAGE);
            }
        }
        if shell.len > 0 { return cli::argument_error(str("unexpected argument '", token[..], "' found"), USAGE); }
        if token[..] != "bash" && token[..] != "elvish" && token[..] != "fish" &&
           token[..] != "powershell" && token[..] != "zsh" { return invalid_shell(token); }
        shell.append(token[..]);
    }
    if shell.len == 0 {
        return cli::argument_error("the following required arguments were not provided:\n  <SHELL>",
            "aster completions <SHELL>");
    }
    var out: u8[>..] = [];
    if shell[..] == "bash" { bash(out); }
    else if shell[..] == "fish" { fish(out); }
    else if shell[..] == "zsh" { zsh(out); }
    else { menu(out, shell[..] == "powershell"); }
    if !duplex::prepare_output() { return 1; }
    let status = duplex::write_stream(out);
    if status == 1 { write_stderr("aster completions: failed to write output\n"); }
    return max(0, status);
}
