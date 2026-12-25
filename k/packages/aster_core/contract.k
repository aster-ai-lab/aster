// Only the trusted global ACL and its host overlays can admit checkers.
// Matching the checker grants evidence, never authority to execute it.
namespace contract;
import std;
import os;
import path;
import .acl;

struct Suite {
    name: u8[] = "",
    workspace: u8[] = "",
    command: u8[] = "",
    covers: u8[] = "",
    transient: u8[] = "",
}

fn pattern_valid(s: const u8[:], transient: bool) -> bool {
    if s.len == 0 || s.len > 4096 || s[0] == '/' || contains(s, 0) || contains(s, '\\') || contains(s, ':') || contains(s, '\r') || contains(s, '\n') { return false; }
    let prefix = ends_with(s, "/**");
    let body = if prefix { s[..s.len - 3] } else { s };
    let segments = split(body, '/');
    if body.len == 0 { return false; }
    for item, i in segments {
        if item.len == 0 || item == "." || item == ".." { return false; }
        let k = find(item, "*");
        if k >= 0 && (prefix || !transient || i == 0 || i + 1 != segments.len || contains(item[k + 1..], '*')) { return false; }
    }
    return true;
}

fn matches(pattern: const u8[:], name: const u8[:]) -> bool {
    if pattern.len == 0 || name.len == 0 { return false; }
    if ends_with(pattern, "/**") {
        let base = pattern[..pattern.len - 3];
        return name.len > base.len && starts_with(name, base) && name[base.len] == '/';
    }
    let wildcard = find(pattern, "*");
    if wildcard < 0 { return pattern == name; }
    return name.len + 1 >= pattern.len && starts_with(name, pattern[..wildcard]) && ends_with(name, pattern[wildcard + 1..]) &&
        !contains(name[wildcard..], '/');
}

fn contains_path(patterns: const u8[:], name: const u8[:]) -> bool {
    for pattern in split(patterns, '\n') { if matches(pattern, name) { return true; } }
    return false;
}

fn patterns(input: acl::Scanner&, out: u8[>..]&, transient: bool) -> bool {
    if out.len > 0 || acl::next(input).tag != '[' { return false; }
    var count = 0;
    var comma = false;
    loop {
        let token = acl::next(input);
        if token.tag == ']' { return count > 0; }
        if token.tag == ',' && count > 0 && !comma { comma = true; continue; }
        var text: u8[>..] = [];
        if token.tag != 's' || count >= 256 || !acl::string_value(token, text) { return false; }
        var clean = trim(text[..]);
        while starts_with(clean, "./") { clean = clean[2..]; }
        if !pattern_valid(clean, transient) || out.len + clean.len >= 262144 { return false; }
        if count > 0 { out.push('\n'); }
        out.append(clean);
        comma = false;
        count++;
    }
}

fn parse(input: acl::Scanner&, name: const u8[:], suites: Suite[>..]&) -> bool {
    if trim(name).len == 0 || name.len > 256 || contains(name, 0) || suites.len >= 256 { return false; }
    var root: u8[>..] = [];
    var command: u8[>..] = [];
    var covers: u8[>..] = [];
    var transient: u8[>..] = [];
    loop {
        let field = acl::next(input);
        if field.tag == '}' { break; }
        if field.tag == ',' { continue; }
        if field.tag != 'w' || acl::next(input).tag != '=' { return false; }
        if field.raw == "covers" {
            if !patterns(input, covers, false) { return false; }
        } else if field.raw == "transient_artifacts" {
            if !patterns(input, transient, true) { return false; }
        } else {
            let token = acl::next(input);
            if token.tag != 's' { return false; }
            if field.raw == "workspace" && root.len == 0 {
                if !acl::string_value(token, root) || root.len == 0 || root.len > 4096 || contains(root[..], 0) || !path::is_abs(root) { return false; }
            } else if field.raw == "command" && command.len == 0 {
                if !acl::string_value(token, command) || trim(command[..]).len == 0 || command.len > 65536 || contains(command[..], 0) { return false; }
            } else { return false; }
        }
    }
    if covers.len == 0 || root.len == 0 || command.len == 0 { return false; }
    for item in split(transient[..], '\n') {
        if item.len == 0 { continue; }
        for cover in split(covers[..], '\n') {
            if matches(item, cover) || matches(cover, item) { return false; }
        }
    }
    var resolved: u8[>..] = [];
    if !realpath(root, resolved) || !is_dir(resolved) { return false; }
    for suite in suites {
        if suite.name == name && suite.workspace == resolved[..] { return false; }
    }
    suites.push(Suite { name: name, workspace: resolved[..], command: command[..], covers: covers[..], transient: transient[..] });
    return true;
}

fn applies(suites: const Suite[:], workspace: const u8[:]) -> bool {
    for item in suites { if item.workspace == workspace { return true; } }
    return false;
}
