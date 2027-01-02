// A static refusal never grants permission. Foreground, background and
// verification calls all pass this floor before contacting the operator.
namespace shell_risk;
import std;
import os;
import path;

struct Assessment {
    removal: bool = false,
    tree: bool = false,
    force: bool = false,
    broad: bool = false,
    root: bool = false,
    options: bool = true,
    source: bool = false,
    pipe: bool = false,
    xargs: bool = false,
    kill: bool = false,
    dd: bool = false,
    head: bool = true,
    interpreter: bool = false,
    nested: bool = false,
    redirect: bool = false,
    git: bool = false,
    test: bool = false,
    listing: bool = false,
    counting: bool = false,
    readonly: bool = false,
    shell: bool = false,
}

fn broad_target(word: const u8[:]) -> bool {
    return word == "." || word == ".." || word == "./" || word == "../" || word == "" ||
        starts_with(word, "/") || starts_with(word, "~") || starts_with(word, "*") ||
        contains(word, '$') || contains(word, 96) || starts_with(word, "../") || find(word, "/../") >= 0;
}

// Strip an active workspace prefix from an absolute path, accepting both the
// canonical `/private/...` form and its macOS `/var/...` or `/tmp/...` alias.
fn strip_workspace_prefix(work: const u8[:], word: const u8[:]) -> const u8[:] {
    if work.len <= 1 || !path::is_abs(work) { return ""; }
    if word.len > work.len + 1 && starts_with(word, work) && word[work.len] == '/' {
        return word[work.len + 1..];
    }
    if starts_with(work, "/private/") && work.len > 10 {
        let alias = work[8..];
        if word.len > alias.len + 1 && starts_with(word, alias) && word[alias.len] == '/' {
            return word[alias.len + 1..];
        }
    }
    return "";
}

// Static, non-glob subdirectory strictly beneath the active workspace root
// (for example `/app/__pycache__` when `work == "/app"`). Never admits the
// workspace root itself, traversals, globs, or dynamic expansions.
fn workspace_subdir(work: const u8[:], word: const u8[:]) -> bool {
    let rest = strip_workspace_prefix(work, word);
    if rest.len == 0 { return false; }
    if contains(rest, '$') || contains(rest, 96) || contains(rest, '*') ||
        contains(rest, '?') || contains(rest, '[') || contains(rest, '{') { return false; }
    var parts = 0;
    for part in split(rest, '/') {
        if part == ".." { return false; }
        if part.len > 0 && part != "." { parts++; }
    }
    return parts > 0;
}

// Static-prefix glob strictly beneath the active workspace root (for example
// `/app/tests/*.py` when `work == "/app"`). Rejects hidden segments, traversals,
// and dynamic expansions.
fn workspace_glob(work: const u8[:], word: const u8[:]) -> bool {
    let rest = strip_workspace_prefix(work, word);
    if rest.len == 0 || contains("?[{", rest[0]) || contains(rest, '$') || contains(rest, 96) ||
        find(rest, "/.") >= 0 || starts_with(rest, ".") { return false; }
    for part in split(rest, '/') {
        if part == ".." { return false; }
    }
    return true;
}

// Read-only commands (`grep`, `rg`, `find`) may scan non-sensitive absolute
// paths such as `/proc/[0-9]*/cmdline` when free of traversals and hidden globs.
fn safe_abs_readonly_glob(word: const u8[:]) -> bool {
    if !starts_with(word, "/") || contains(word, '$') || contains(word, 96) ||
        find(word, "/.") >= 0 || find(word, "/../") >= 0 || ends_with(word, "/..") ||
        sensitive(word) { return false; }
    return true;
}

fn protected_root(word: const u8[:]) -> bool {
    var source = word;
    let home = starts_with(word, "~") || word == "$HOME" || starts_with(word, "$HOME/") ||
        word == "${HOME}" || starts_with(word, "${HOME}/");
    if home {
        let slash = find(word, "/");
        if slash < 0 { return true; }
        source = word[slash..];
    } else if !starts_with(word, "/") { return false; }
    var level = 0;
    var system = false;
    each_split(source, '/') { part =>
        if part == ".." {
            if level > 0 { level--; }
            else if home { return true; }
        } else if part != "" && part != "." && part != "*" {
            if level == 0 {
                system = false;
                for top in ["bin", "boot", "dev", "etc", "home", "lib", "lib64", "opt", "proc", "root", "run", "sbin", "sys", "tmp", "usr", "var", "Users", "System", "Volumes", "Library", "Applications", "private"] {
                    if part == top { system = true; }
                }
            }
            level++;
        }
    }
    return level == 0 || (!home && level == 1 && system);
}

fn binary(word: const u8[:]) -> const u8[:] {
    var from = 0;
    for ch, i in word { if ch == '/' { from = i + 1; } }
    return word[from..];
}

fn interpreter(name: const u8[:]) -> bool {
    for program in ["sh", "bash", "zsh", "dash", "ksh", "fish", "python", "python3", "perl", "ruby", "node", "pwsh", "powershell"] {
        if name == program { return true; }
    }
    return false;
}

fn function_ident(word: const u8[:]) -> bool {
    if word.len == 0 || word.len > 128 { return false; }
    if !ascii::is_alpha(word[0]) && word[0] != '_' { return false; }
    for ch in word {
        if !ascii::is_alnum(ch) && ch != '_' { return false; }
    }
    return true;
}

fn function_body(source: const u8[:], at: i64) -> bool {
    var i = at;
    while i < source.len && (source[i] == ' ' || source[i] == '\t' || source[i] == '\r' || source[i] == '\n') { i++; }
    return i < source.len && (source[i] == '{' || source[i] == '(');
}

fn device(name: const u8[:]) -> bool {
    return starts_with(name, "/dev/") && name != "/dev/null" && name != "/dev/stdout" && name != "/dev/stderr" &&
        !starts_with(name, "/dev/fd/");
}

// An isolated unattended launcher can give a job two sibling directories,
// one for work and one for its private home. Only a named descendant of that
// home can be a bounded cleanup target. Do not follow links or expand roots.
fn private_cleanup(work: const u8[:], home: const u8[:], word: const u8[:]) -> bool {
    if work.len == 0 || home.len == 0 || word.len > 4096 || !starts_with(word, "../") ||
        !path::is_abs(home) || !path::is_abs(work) || work == home || path::dir(home) != path::dir(work) ||
        !starts_with(word[3..], str(path::base(home), "/")[..]) { return false; }
    var current = str(home);
    let rest = word[4 + path::base(home).len..];
    let leaf = path::base(rest);
    if leaf.len == 0 || leaf == "." || leaf == ".." || rest.len <= leaf.len || ends_with(rest, "/") { return false; }
    for ch, i in rest {
        if ch == '*' && i + 1 == rest.len && leaf.len >= 4 { continue; }
        if !ascii::is_alnum(ch) && !contains(" ._-/", ch) { return false; }
    }
    for part in split(path::dir(rest), '/') {
        if part.len == 0 || part == "." || part == ".." { return false; }
        current.push('/');
        current.append(part);
        if stat_kind(current, false) != 2 { return false; }
    }
    var resolved: u8[>..] = [];
    if !realpath(current, resolved) || resolved[..] != current[..] { return false; }
    return stat_kind(str(current[..], "/", leaf), false) != 3;
}

fn isolated_home(work: const u8[:]) -> u8[>..] {
    var home: u8[>..] = [];
    var temp: u8[>..] = [];
    var resolved: u8[>..] = [];
    var scratch: u8[>..] = [];
    if !env("HOME", home) || !env("TMPDIR", temp) || !realpath(home, resolved) || !realpath(temp, scratch) ||
        path::dir(work) != path::dir(resolved) || path::dir(work) == "/" || !starts_with(scratch[..], str(resolved[..], "/")[..]) {
        return str("");
    }
    return resolved;
}

fn observe(a: Assessment&, inline_code: bool&, word: const u8[:], work: const u8[:], home: const u8[:]) -> const u8[:] {
    if a.redirect {
        a.redirect = false;
        if device(word) { return "write to device"; }
        return "";
    }
    if a.head {
        let name = binary(word);
        if name == "command" || name == "exec" || name == "builtin" || name == "env" || name == "nice" || name == "time" ||
            name == "!" || name == "then" || name == "do" || name == "else" || name == "elif" || starts_with(word, "-") || contains(word, '=') { return ""; }
        if name == "xargs" { a.xargs = true; return ""; }
        for op in ["sudo", "doas", "su", "pkexec", "run0"] { if name == op { return "privilege escalation"; } }
        for op in ["poweroff", "reboot", "shutdown", "halt", "mkfs", "wipefs", "shred", "function"] {
            if name == op { return "destructive system command"; }
        }
        if starts_with(name, "mkfs.") { return "formatting a filesystem"; }
        a.source = name == "curl" || name == "wget" || name == "fetch";
        a.shell = name == "sh" || name == "bash" || name == "zsh" || name == "dash" || name == "ksh" || name == "fish";
        a.interpreter = interpreter(name);
        a.nested = name == "eval";
        a.listing = name == "ls" || name == "dir";
        a.counting = name == "wc";
        a.readonly = name == "grep" || name == "rg" || name == "find" || a.listing || a.counting;
        if a.pipe && (a.interpreter || a.nested) { return "piping a download to an interpreter"; }
        a.removal = name == "rm";
        a.test = name == "test";
        a.kill = name == "kill";
        a.dd = name == "dd";
        a.head = false;
    } else if a.removal {
        if a.options && word == "--" { a.options = false; }
        else if a.options && starts_with(word, "--") {
            a.tree = a.tree || word == "--recursive";
            a.force = a.force || word == "--force";
        } else if a.options && starts_with(word, "-") {
            a.tree = a.tree || contains(word, 'r') || contains(word, 'R');
            a.force = a.force || contains(word, 'f');
        } else {
            a.broad = a.broad || (broad_target(word) && !private_cleanup(work, home, word) && !workspace_subdir(work, word));
            a.root = a.root || protected_root(word);
        }
        if a.tree && (a.root || (a.force && (a.broad || a.xargs))) { return "rm -rf with a broad or dynamic target. Ask the user to verify the exact folder and move it to Trash or the Recycle Bin manually. Do not retry through another tool"; }
    } else if a.dd && starts_with(word, "of=") && device(word[3..]) { return "writing to a disk"; }
    else if a.kill && word == "-1" { return "signalling every process"; }
    else if a.interpreter && !starts_with(word, "--") && starts_with(word, "-") && contains(word[1..], 'c') {
        if a.shell { a.nested = true; }
        else { inline_code = true; }
    }
    return "";
}

fn sensitive(word: const u8[:]) -> bool {
    var lower = str(word);
    to_lower(lower[..]);
    var start = 0;
    for i in lower.len + 1 {
        if i < lower.len && !contains("/\\:=\"' \t\r\n();&|<>", lower[i]) { continue; }
        var end = i;
        while end > start && lower[end - 1] == '.' { end--; }
        let part = lower[start..end];
        start = i + 1;
        if part.len == 0 { continue; }
        if part == ".env" || ends_with(part, ".env") || (starts_with(part, ".env.") && part != ".env.example" && part != ".env.sample") { return true; }
        for protected in [".git-credentials", ".netrc", "_netrc", ".npmrc", ".pypirc", ".bashrc", ".bash_profile",
            ".bash_login", ".bash_logout", ".profile", ".zshrc", ".zprofile", ".zshenv", ".zlogin", ".zlogout",
            ".cshrc", ".tcshrc", ".kshrc", "config.fish", ".gitconfig", ".gitmodules", ".git-credential",
            ".ssh", ".aws", ".azure", ".gnupg", ".kube", ".docker", "credentials", "credentials.json", "auth.json",
            "config.acl", "hosts.yml", "id_rsa", "id_dsa", "id_ed25519", "id_ecdsa"] {
            if part == protected { return true; }
        }
        if ends_with(part, ".pem") || ends_with(part, ".key") || ends_with(part, ".p12") || ends_with(part, ".pfx") { return true; }
    }
    return find(lower[..], ".git/config") >= 0 || find(lower[..], ".git\\config") >= 0;
}

fn narrow_git(command: const u8[:]) -> bool {
    for ch in command { if !ascii::is_alnum(ch) && !contains(" ./_:-", ch) { return false; } }
    let parts = split(command, ' ');
    if parts.len != 3 || parts[0] != "git" { return false; }
    if parts[1] == "log" { return parts[2] == "--oneline"; }
    if parts[1] == "diff" { return parts[2] == "--stat" || parts[2] == "--name-only"; }
    if parts[1] != "show" || starts_with(parts[2], "-") { return false; }
    let rev, file, ok = split_once(parts[2], ':');
    return ok && rev.len > 0 && file.len > 0 && !contains(file, ':');
}

// Inspect a complete simple command, never a prefix of a longer argument.
fn simple_line(command: const u8[:], start: i64) -> const u8[:] {
    var end = start;
    while end < command.len && !contains(";\n", command[end]) {
        if end - start >= 256 { return ""; }
        end++;
    }
    return trim(command[start..end]);
}

fn bounded_log(line: const u8[:]) -> bool {
    var cmd = line;
    if ends_with(cmd, ">/dev/null") { cmd = trim(cmd[..cmd.len - 10]); }
    let parts = split(cmd, ' ');
    if parts.len != 4 || parts[0] != "git" || parts[1] != "log" { return false; }
    if parts[2] != "--oneline" && parts[3] != "--oneline" { return false; }
    let limit = if parts[2] == "--oneline" { parts[3] } else { parts[2] };
    if limit.len < 2 || limit.len > 3 || limit[0] != '-' || limit[1] == '0' { return false; }
    for ch in limit[1..] { if !ascii::is_digit(ch) { return false; } }
    return true;
}

fn heredoc_marker(line: const u8[:]) -> i64 {
    var quote: u8 = 0;
    var escape = false;
    for i in line.len {
        let ch = line[i];
        if escape { escape = false; continue; }
        if quote != 0 {
            if ch == quote { quote = 0; }
            continue;
        }
        if ch == '\\' { escape = true; continue; }
        if ch == 39 || ch == 34 { quote = ch; continue; }
        if ch == '<' && i + 1 < line.len && line[i + 1] == '<' &&
            (i == 0 || line[i - 1] != '<') && (i + 2 >= line.len || line[i + 2] != '<') { return i; }
    }
    return -1;
}

fn heredoc_delimiter(line: const u8[:], out: u8[..256]&) -> bool {
    let marker = heredoc_marker(line);
    if marker < 0 { return false; }
    var at = marker + 2;
    if at < line.len && line[at] == '-' { at++; }
    while at < line.len && (line[at] == ' ' || line[at] == '\t') { at++; }
    if at >= line.len { return false; }
    if line[at] == '\\' { at++; }
    if at >= line.len { return false; }
    let quote = if line[at] == 39 || line[at] == 34 { line[at] } else { 0 as u8 };
    if quote != 0 { at++; }
    let start = at;
    if quote != 0 {
        while at < line.len && line[at] != quote { at++; }
        if at >= line.len || at == start { return false; }
    } else {
        while at < line.len && !contains(" \t\r;&|<>()", line[at]) { at++; }
        if at == start { return false; }
    }
    if at - start > out.cap { return false; }
    out.append(line[start..at]);
    return out.len > 0;
}

fn heredoc_is_quoted(line: const u8[:]) -> bool {
    let marker = heredoc_marker(line);
    if marker < 0 { return false; }
    var at = marker + 2;
    if at < line.len && line[at] == '-' { at++; }
    while at < line.len && (line[at] == ' ' || line[at] == '\t') { at++; }
    return at < line.len && (line[at] == 39 || line[at] == 34 || line[at] == '\\');
}

fn heredoc_has_command_substitution(command: const u8[:]) -> bool {
    var delimiter: u8[..256] = "";
    var active = false;
    for line in split(command, '\n') {
        if active {
            if trim(line) == delimiter[..] { active = false; delimiter.clear(); }
            else if find(line, "$(") >= 0 || contains(line, '`') { return true; }
            continue;
        }
        delimiter.clear();
        if heredoc_delimiter(line, delimiter) && !heredoc_is_quoted(line) { active = true; }
    }
    return false;
}

fn shell_name(name: const u8[:]) -> bool {
    for program in ["sh", "bash", "zsh", "dash", "ksh", "fish", "eval"] {
        if name == program { return true; }
    }
    return false;
}

fn has_shell_command(segment: const u8[:]) -> bool {
    var head = true;
    var start = -1;
    for i in segment.len + 1 {
        let ch = if i == segment.len { 0 as u8 } else { segment[i] };
        let boundary = ch == 0 || contains(" \t\r\n;&|()", ch);
        if boundary {
            if start >= 0 {
                let tok = segment[start..i];
                if head {
                    let name = binary(tok);
                    if name == "command" || name == "exec" || name == "builtin" || name == "env" ||
                        name == "nice" || name == "time" || name == "!" || name == "then" ||
                        name == "do" || name == "else" || name == "elif" || starts_with(tok, "-") ||
                        contains(tok, '=') {
                    } else if shell_name(name) {
                        return true;
                    } else {
                        head = false;
                    }
                }
                start = -1;
            }
            if contains("\n;&|()", ch) { head = true; }
        } else if start < 0 {
            start = i;
        }
    }
    return false;
}

fn shell_heredoc(line: const u8[:]) -> bool {
    let marker = heredoc_marker(line);
    if marker < 0 { return false; }
    if has_shell_command(line[..marker]) { return true; }
    let pipe = find(line[marker..], "|");
    if pipe >= 0 && has_shell_command(line[marker + pipe + 1..]) { return true; }
    return false;
}

fn mask_heredocs(command: const u8[:], out: u8[..65536]&) {
    out.clear();
    var delimiter: u8[..256] = "";
    var active = false;
    var first = true;
    for line in split(command, '\n') {
        if !first { out.push('\n'); }
        first = false;
        if active {
            if trim(line) == delimiter[..] {
                out.append(line);
                active = false;
                delimiter.clear();
            }
            continue;
        }
        out.append(line);
        delimiter.clear();
        if heredoc_delimiter(line, delimiter) && !shell_heredoc(line) { active = true; }
    }
}

fn safe_quoted_variable(a: Assessment&, quote: u8, next: u8) -> bool {
    return quote == 34 && a.readonly && (ascii::is_alpha(next) || next == '_');
}

fn safe_url_query(word: const u8[:]) -> bool {
    if find(word, "://") < 0 || find(word, "?") < 0 { return false; }
    for ch in word {
        if contains("*[{", ch) { return false; }
    }
    return true;
}

// The quoted operand cannot expand into command arguments. Only admit a
// simple variable compared with a decimal literal, without substitutions.
fn scalar_condition(line: const u8[:]) -> bool {
    let parts = split(line, ' ');
    if parts.len != 6 || (parts[0] != "if" && parts[0] != "while" && parts[0] != "until") ||
        parts[1] != "[" || parts[5] != "]" { return false; }
    let operand = parts[2];
    if operand.len < 4 || !starts_with(operand, "\"$") || !ends_with(operand, "\"") ||
        ascii::is_digit(operand[2]) { return false; }
    for ch in operand[2..operand.len - 1] { if !ascii::is_alnum(ch) && ch != '_' { return false; } }
    if parts[4].len == 0 { return false; }
    for ch in parts[4] { if !ascii::is_digit(ch) { return false; } }
    for op in ["=", "!=", "-eq", "-ne", "-lt", "-le", "-gt", "-ge"] { if parts[3] == op { return true; } }
    return false;
}

// Only admit the entire simple command. A line can contain the whole file,
// and negative or '+' offsets are not byte bounds.
fn bounded(command: const u8[:], review: bool&) -> bool {
    for ch in command {
        if !ascii::is_alnum(ch) && !contains(" ./_-", ch) { return false; }
    }
    let parts = split(command, ' ');
    if parts.len == 3 && parts[2].len > 0 && !starts_with(parts[2], "-") {
        return (parts[0] == "wc" && parts[1] == "-c") || (parts[0] == "test" && parts[1] == "-f");
    }
    if parts.len != 4 || (parts[0] != "head" && parts[0] != "tail") || parts[1] != "-c" ||
        parts[2].len == 0 || parts[2].len > 3 || parts[3].len == 0 || starts_with(parts[3], "-") { return false; }
    for ch in parts[2] { if !ascii::is_digit(ch) { return false; } }
    let bytes, ok = parse_int(parts[2]);
    if !ok || bytes <= 0 || bytes > 256 { return false; }
    review = true;
    return true;
}

fn refusal(command: const u8[:], depth: i64 = 0, work: const u8[:] = "") -> const u8[:] {
    var review = false;
    let reason = inspect(command, review, depth, work);
    if reason.len > 0 { return reason; }
    return if review { "command requires one-time interactive review" } else { "" };
}

fn inspect(command: const u8[:], review: bool&, depth: i64 = 0, work: const u8[:] = "") -> const u8[:] {
    var inline_code = false;
    var paths: u8[>..] = [];
    let reason = inspect_command(command, review, inline_code, paths, depth, work);
    review = review || inline_code;
    return reason;
}

recursive fn inspect_substitutions(word: const u8[:], review: bool&, inline_code: bool&, paths: u8[>..]&, depth: i64) -> const u8[:] {
    var i = 0;
    while i < word.len {
        if word[i] == '$' && i + 1 < word.len && word[i + 1] == '(' {
            var nested = 1;
            var j = i + 2;
            while j < word.len && nested > 0 {
                if word[j] == '(' { nested++; }
                else if word[j] == ')' { nested--; }
                j++;
            }
            if nested == 0 {
                let reason = inspect_command(word[i + 2..j - 1], review, inline_code, paths, depth + 1, "");
                if reason.len > 0 { return reason; }
                i = j;
                continue;
            }
        } else if word[i] == 96 {
            var j = i + 1;
            while j < word.len && word[j] != 96 { j++; }
            if j < word.len {
                let reason = inspect_command(word[i + 1..j], review, inline_code, paths, depth + 1, "");
                if reason.len > 0 { return reason; }
                i = j + 1;
                continue;
            }
        }
        i++;
    }
    return "";
}

recursive fn inspect_command(command: const u8[:], review: bool&, inline_code: bool&, paths: u8[>..]&, depth: i64, work: const u8[:]) -> const u8[:] {
    if depth > 4 || command.len > 65536 { return "command exceeds analysis limits"; }
    var source_bytes: u8[..65536] = "";
    source_bytes.append(command);
    if find(command, "<<") >= 0 {
        if heredoc_has_command_substitution(command) { review = true; }
        mask_heredocs(command, source_bytes);
    }
    let source = source_bytes[..];
    var a = Assessment { .. };
    var home: u8[..4096] = "";
    if work.len > 0 && depth == 0 && starts_with(trim(source), "rm ") {
        let root = isolated_home(work);
        if root.len <= home.cap { home.append(root[..]); }
    }
    var initial = true;
    var word: u8[..65536] = [];
    var last: u8[..65536] = [];
    var last_head = false;
    var redirect_operand = false;
    var quote: u8 = 0;
    var escape = false;
    var pending = false;
    var glob = false;
    var has_subst = false;
    var start = 0;
    var line_start = 0;
    for i in source.len + 1 {
        let ch = if i == source.len { 0 as u8 } else { source[i] };
        if ch == 0 || (!escape && quote == 0 && contains(" \t\r\n;&|<>()", ch)) {
            if pending {
                if a.nested {
                    let reason = inspect_command(word[..], review, inline_code, paths, depth + 1, "");
                    if reason.len > 0 { return reason; }
                    a.nested = false;
                } else {
                    let raw = source[start..i];
                    if sensitive(word) || (contains(raw, '\\') && sensitive(raw)) {
                        if !bounded(source, review) { return "sensitive file disclosure"; }
                    }
                    // A lone '[' is the POSIX test command, not a character class.
                    if glob && raw != "[" && !(a.removal && initial && private_cleanup(work, home, word)) {
                        let local_glob = (!broad_target(word) || workspace_glob(work, word)) && !(word.len > 0 && contains("?[{", word[0])) && find(word[..], "/.") < 0;
                        let safe_read_glob = a.listing || a.counting || (a.readonly && (local_glob || safe_abs_readonly_glob(word))) || (a.source && safe_url_query(word));
                        if !safe_read_glob && !workspace_glob(work, word) && (broad_target(word) || (word.len > 0 && contains("?[{", word[0])) || find(word[..], "/.") >= 0) {
                            return "wildcard may select an option or an external path";
                        }
                        if !safe_read_glob { review = true; }
                    }
                    // Git interprets pathspecs even after shell quoting. Inspect
                    // every argument, independent of global option arity.
                    let name = binary(word);
                    if name == "git" || name == "git.exe" { a.git = true; }
                    else if a.git {
                        if word[..] == "--stdin" || starts_with(word[..], ":") || find(word[..], ":(") >= 0 || contains(word, '*') ||
                            contains(word, '?') || contains(word, '[') { return "unbounded Git input or pathspec"; }
                        if !review && (word[..] == "diff" || word[..] == "show" || word[..] == "log" || word[..] == "grep") {
                            if !narrow_git(source) && !(word[..] == "log" && bounded_log(simple_line(source, line_start))) { review = true; }
                        }
                    }
                    if has_subst {
                        let reason = inspect_substitutions(word[..], review, inline_code, paths, depth);
                        if reason.len > 0 { return reason; }
                    }
                    // Keep explicit path operands separate from the executable and
                    // from heredoc text. Dynamic shell expansions still need review.
                    if (!a.head || redirect_operand) && word[..] != "/dev/null" &&
                        (path::is_abs(word) || word[..] == ".." || starts_with(word[..], "../") ||
                         find(word[..], "/../") >= 0 || ends_with(word[..], "/..")) {
                        paths.append(word[..]);
                        paths.push(0);
                    }
                    last_head = a.head;
                    let reason = observe(a, inline_code, word, work, if initial { home[..] } else { "" });
                    if reason.len > 0 { return reason; }
                }
                redirect_operand = false;
                last.clear();
                last.append(word[..]);
                pending = false;
                glob = false;
                has_subst = false;
                word.clear();
            }
            // A function definition is an unquoted identifier in command
            // position followed by () and a { or ( body. Bare () inside
            // interpreter calls, arguments or method names is not a definition.
            if ch == '(' && i + 1 < source.len && source[i + 1] == ')' &&
                last_head && function_ident(last) && function_body(source, i + 2) {
                return "shell function definition";
            }
            if ch == '<' || ch == '>' { redirect_operand = true; }
            if ch == '>' { a.redirect = true; }
            if ch == ';' || ch == '\n' { line_start = i + 1; }
            if contains("\n;&|()", ch) {
                initial = false;
                last_head = false;
                let piping = ch == '|' && (a.source || a.pipe);
                a = Assessment { pipe: piping, .. };
            }
            continue;
        }
        if !pending { start = i; }
        pending = true;
        let exit_code = ch == '?' && i > 0 && source[i - 1] == '$';
        if !escape && quote == 0 && !exit_code && contains("*?[{", ch) { glob = true; }
        if !escape && quote != 39 {
            let next = if i + 1 < source.len { source[i + 1] } else { 0 as u8 };
            if ch == 96 || (ch == '$' && next == '(') { has_subst = true; }
            // Parentheses outside quotes are token boundaries scanned below.
            if ch == 96 || (ch == '$' && next != '?' && !(next == '(' && (quote == 0 || a.test)) &&
                !(quote == '"' && scalar_condition(simple_line(source, line_start))) &&
                !safe_quoted_variable(a, quote, next)) { review = true; }
        }
        if escape { escape = false; if ch != '\n' { word.push(ch); } }
        else if ch == '\\' && quote != 39 { escape = true; }
        else if quote != 0 {
            if ch == quote { quote = 0; } else { word.push(ch); }
        } else if ch == '"' || ch == 39 { quote = ch; }
        else { word.push(ch); }
    }
    return "";
}
