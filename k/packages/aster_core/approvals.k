// Reusable approvals are stored outside the repository, scoped to its canonical
// path. Any unsupported command, ambiguous syntax or invalid store asks again.
namespace approvals;
import std;
import os;
import path;
import json;
import .acl;
import .config;
import .store;
import .value;
import .policy;

// Only the ACP dispatcher mutates this session-local state. An old queued
// prompt is not evidence that the user has returned to the keyboard.
struct Circuit {
    streak: i64 = 0,
}

fn can_ask(state: const Circuit&) -> bool {
    return state.streak >= 0 && state.streak < 3;
}

fn expired(state: Circuit&) {
    if can_ask(state) { state.streak++; }
}

fn interaction(state: Circuit&, fresh: bool) {
    if fresh { state.streak = 0; }
}

fn state_dir(workspace: const u8[:], create: bool, dir: u8[>..]&) -> bool {
    var root: u8[>..] = [];
    if !env("ASTER_STATE_HOME", root) || root.len == 0 {
        var host: u8[>..] = [];
        host_os(host);
        let home = config::home();
        if host[..] == "windows" {
            if !env("LOCALAPPDATA", root) || root.len == 0 { return false; }
            root.append("/Aster/State");
        } else if home.len == 0 { return false; }
        else if host[..] == "macos" || host[..] == "darwin" { root.append(config::join_path(home, "Library/Application Support/Aster/State")); }
        else if env("XDG_STATE_HOME", root) && root.len > 0 { root.append("/aster"); }
        else { root.append(config::join_path(home, ".local/state/aster")); }
    }
    if !path::is_abs(root) || !config::clean(root) || root.len > 3800 { return false; }
    if stat_kind(root, false) == 0 && create && !os::make_dir_all(root) { return false; }
    var resolved: u8[>..] = [];
    if stat_kind(root, false) != 2 || !realpath(root, resolved) || resolved[..] == workspace || starts_with(resolved[..], str(workspace, "/")[..]) { return false; }
    dir.append(config::join_path(resolved, "code"));
    if create { return store::private_dir(dir); }
    return stat_kind(dir, false) == 2;
}

fn list_has(list: const u8[:], word: const u8[:]) -> bool {
    if word.len == 0 { return false; }
    for s in split(list, ' ') { if word == s { return true; } }
    return false;
}

fn plain(word: const u8[:]) -> bool {
    if word.len == 0 || word.len > 64 || word[0] == '.' || word[0] == '-' { return false; }
    for c in word { if !ascii::is_alnum(c) && !contains("_-.:", c) { return false; } }
    return true;
}

fn make_option(arg: const u8[:]) -> bool {
    if list_has("-B -k -n -q -s -v --version --quiet --dry-run --keep-going", arg) { return true; }
    if !starts_with(arg, "-j") || arg.len < 3 || arg.len > 4 { return false; }
    let jobs, ok = parse_int(arg[2..]);
    return ok && jobs > 0 && jobs <= 64;
}

fn rule(command: const u8[:]) -> u8[>..] {
    if command.len == 0 || command.len > 4096 { return str(""); }
    // Reject quoted, escaped, redirected, chained, environment-expanding or
    // wildcard forms. They retain the one-shot explicit approval path.
    for c in command {
        if !ascii::is_alnum(c) && !contains(" _-.:/", c) { return str(""); }
    }
    let words = split(trim(command), ' ');
    if words.len == 0 || !plain(words[0]) { return str(""); }
    let program = words[0];
    if program == "make" || program == "just" {
        if words.len < 2 || !plain(words[1]) { return str(""); }
        for arg in words[2..] {
            if program == "make" && !make_option(arg) { return str(""); }
            if program == "just" && !list_has("-q --quiet --dry-run", arg) { return str(""); }
        }
        return str(program, " ", words[1]);
    }
    if program == "git" || program == "cargo" || program == "go" {
        if words.len < 2 { return str(""); }
        let allowed = if program == "git" { "status diff log show rev-parse ls-files blame grep shortlog describe" }
            else if program == "go" { "build test vet fmt list" }
            else { "build check test clippy fmt doc tree metadata bench" };
        if !list_has(allowed, words[1]) { return str(""); }
        for arg in words[2..] {
            if starts_with(arg, "/") || find(arg, "..") >= 0 || contains(arg, ':') { return str(""); }
            if starts_with(arg, "-") && !list_has("-v -q --quiet --all --workspace --locked --offline --release --lib --tests --stat --short --oneline --porcelain --no-pager --name-only", arg) { return str(""); }
        }
        return str(program, " ", words[1]);
    }
    if list_has("npm pnpm yarn bun", program) {
        if words.len == 2 && words[1] == "test" { return str(program, " test"); }
        if words.len == 3 && words[1] == "run" && plain(words[2]) { return str(program, " run ", words[2]); }
        return str("");
    }
    if list_has("ls pwd cat head tail wc grep rg which file stat du df tree diff pytest", program) {
        for arg in words[1..] {
            if starts_with(arg, "/") || find(arg, "..") >= 0 || contains(arg, ':') || starts_with(arg, ".") { return str(""); }
            if starts_with(arg, "-") && !list_has("-a -l -la -al -n -c -h -i -q -v -r -s -w --files --version --help", arg) { return str(""); }
        }
        return str(program);
    }
    return str("");
}

fn eligible(raw: const u8[:]) -> u8[>..] {
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let args, err = json::parse(raw, doc, decoded);
    if err.len > 0 || !value::is_object(args) { return str(""); }
    let perms = json::member(args, "sandbox_permissions");
    if value::encode(perms)[..] != "null" && value::text(args, "sandbox_permissions") != "use_default" { return str(""); }
    if value::flag(args, "run_in_background") || json::member(args, "cwd") || json::member(args, "env") { return str(""); }
    return rule(value::text(args, "command"));
}

fn project(raw: const u8[:], workspace: const u8[:], grant: const u8[:], edited: u8[>..]&) -> i64 {
    var found = false;
    var matched = false;
    var input = acl::Scanner { source: raw, .. };
    loop {
        let entry = acl::next(input);
        if entry.tag == 0 { break; }
        if entry.tag != 'w' || entry.raw != "workspace" { return -1; }
        var label: u8[>..] = [];
        if !acl::string_value(acl::next(input), label) || !config::clean(label) || acl::next(input).tag != '{' { return -1; }
        let current = label[..] == workspace;
        if current && matched { return -1; }
        if current { matched = true; }
        if acl::next(input).raw != "rules" || acl::next(input).tag != '=' || acl::next(input).tag != '[' { return -1; }
        var rules: u8[][>..] = [];
        loop {
            let item = acl::next(input);
            if item.tag == ']' { break; }
            if item.tag == ',' && rules.len > 0 { continue; }
            var name: u8[>..] = [];
            if item.tag != 's' || !acl::string_value(item, name) || name.len > 256 || !config::clean(name) || rules.len >= 64 { return -1; }
            if current && grant == name[..] { found = true; }
            rules.push(name[..]);
        }
        if acl::next(input).tag != '}' { return -1; }
        if current && !found { rules.push(grant); }
        format(edited, "workspace ", value::quoted(label)[..], " {\n  rules = [");
        var first = true;
        for item, i in rules {
            if i + 64 < rules.len { continue; }
            if !first { edited.append(", "); }
            first = false;
            json::format_string(edited, item);
        }
        edited.append("]\n}\n");
    }
    if !matched {
        format(edited, "workspace ", value::quoted(workspace)[..], " {\n  rules = [", value::quoted(grant)[..], "]\n}\n");
    }
    return if found { 1 } else { 0 };
}

fn check(workspace: const u8[:], grant: const u8[:], save: bool) -> bool {
    if grant.len == 0 || grant.len > 256 || rule(grant)[..] != grant { return false; }
    var dir: u8[>..] = [];
    if !state_dir(workspace, save, dir) { return false; }
    let lock = config::join_path(dir, ".approvals-write");
    if save {
        let start = clock_ns();
        while !os_detail::make_dir_exclusive(lock) {
            if clock_ns() - start >= 1000000000 { return false; }
            sleep_ms(10);
        }
    }
    defer { if save { delete_dir(lock); } }
    let file = config::join_path(dir, "approvals.acl");
    var source: u8[>..] = [];
    if stat_kind(file, false) != 0 && !store::read_bounded(file, 1048576, source) { return false; }
    var edited: u8[>..] = [];
    let result = project(source, workspace, grant, edited);
    if !save || result != 0 { return result == 1; }
    var verified: u8[>..] = [];
    if edited.len > 1048576 || project(edited, workspace, grant, verified) != 1 || verified[..] != edited[..] { return false; }
    return store::write_private(file, edited);
}
