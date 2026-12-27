namespace permissions;
import std;
import json;
import regex;
import path;
import .config;
import .value;

fn valid_rule(rule: const u8[:]) -> bool {
    if rule.len == 0 || rule.len > 2048 || !config::clean(rule) { return false; }
    if contains(rule, '(') { return ends_with(rule, ")") && rule[0] != '('; }
    return !contains(rule, ')');
}

fn decode(meta: json::Node?, allow: u8[>..]&, deny: u8[>..]&) -> bool {
    let rules = json::member(meta, "permissionRules");
    guard rules else { return true; }
    if !value::is_object(rules) { return false; }
    var seen_allow = false;
    var seen_deny = false;
    var field = rules.first;
    while field {
        if !value::is_array(field) { return false; }
        if field.key == "allow" && !seen_allow { seen_allow = true; }
        else if field.key == "deny" && !seen_deny { seen_deny = true; }
        else { return false; }
        let positive = field.key == "allow";
        json::each(field) { raw =>
            let text, ok = json::as_string(raw);
            let rule = trim(text);
            if !ok || !valid_rule(rule) { return false; }
            if positive { allow.append(rule); allow.push('\n'); }
            else { deny.append(rule); deny.push('\n'); }
            if allow.len > 4096 || deny.len > 4096 { return false; }
        }
        field .= field.next;
    }
    return true;
}

fn lowercase(s: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    for c in s { out.push(if c >= 'A' && c <= 'Z' { c + 32 } else { c }); }
    return out;
}

fn glob(pattern: const u8[:], text: const u8[:], reject: bool) -> bool {
    if pattern == "*" || pattern == "**" { return true; }
    if !contains(pattern, '*') && !contains(pattern, '?') { return text == pattern; }
    if text.len > 65536 || pattern.len > 2048 { return reject; }
    // K regex is unanchored. Rule and argument strings cannot contain a
    // NUL. The two sentinels force a whole-string match including either end.
    if contains(text, 0) || contains(pattern, 0) { return reject; }
    var re = str("\0");
    var i = 0;
    while i < pattern.len {
        let ch = pattern[i];
        i++;
        if ch == '*' && i < pattern.len && pattern[i] == '*' {
            i++;
            if i < pattern.len && pattern[i] == '/' { i++; }
            re.append(".*");
        } else if ch == '*' { re.append("[^/]*"); }
        else if ch == '?' { re.append("[^/]"); }
        else {
            if contains(".+^$()[]{}|\\", ch) { re.push('\\'); }
            re.push(ch);
        }
    }
    re.push(0);
    var error: u8[>..] = [];
    var compiled = regex::compile(re, error);
    if error.len > 0 { return reject; }
    var copy_text = str("\0", text, "\0");
    return regex::matches(compiled, copy_text);
}

fn path_target(run: const u8[:], file: const u8[:]) -> u8[>..] {
    var relative = file;
    if run.len > 0 && starts_with(file, run) && file.len > run.len && contains("/\\", file[run.len]) {
        relative = file[run.len + 1..];
    }
    if path::is_abs(relative) || find(relative, "..") >= 0 {
        var full: u8[>..] = [];
        path::join(run, relative, full);
        if run.len > 0 && full.len > run.len && starts_with(full[..], run) && path::is_sep(full[run.len]) {
            return str(full[run.len + 1..]);
        }
        return full;
    }
    var out: u8[>..] = [];
    for c in relative { out.push(if c == '\\' { '/' } else { c }); }
    var normalized: u8[>..] = [];
    for part in split(out[..], '/') {
        if part == "." || part.len == 0 { continue; }
        if normalized.len > 0 { normalized.push('/'); }
        normalized.append(part);
    }
    return normalized;
}

fn argument(workspace: const u8[:], name: const u8[:], args: json::Node?) -> u8[>..] {
    if name == "read" || name == "write" || name == "edit" || name == "patch" || name == "download" || name == "studio_document_read" || name == "office_read" || name == "office_file" {
        return path_target(workspace, value::text(args, "file_path"));
    }
    if name == "ls" || starts_with(name, "code_") { return path_target(workspace, value::text(args, "path")); }
    if name == "bash" || name == "background" { return str(value::text(args, "command")); }
    if name == "web_fetch" { return str(value::text(args, "url")); }
    if name == "web_search" { return str(value::text(args, "query")); }
    if name == "Skill" { return str(value::text(args, "skill_name")); }
    if name == "search" { return str(value::text(args, "mode"), " ", value::text(args, "query"), " ", value::text(args, "path")); }
    return value::encode(args);
}

fn matches(rules: const u8[:], name: const u8[:], reject: bool, workspace: const u8[:] = "", args: json::Node? = null) -> bool {
    if rules.len == 0 { return false; }
    let actual = lowercase(name);
    for rule in split(rules, '\n') {
        if rule.len == 0 { continue; }
        let tool, rhs, scoped = split_once(rule, '(');
        let label = lowercase(trim(tool));
        let server = starts_with(label[..], "mcp__") && starts_with(actual[..], str(label[..], "__")[..]);
        let alias = (label[..] == "grep" || label[..] == "glob") && actual[..] == "search" && value::text(args, "mode") == label[..];
        if !server && !alias && !glob(label, actual, reject) { continue; }
        if !scoped || rhs == "*)" { return true; }
        if !args || !ends_with(rhs, ")") { continue; }
        let pat = rhs[..rhs.len - 1];
        let target = argument(workspace, name, args);
        let command = name == "bash" || name == "background";
        if command && !reject && (contains(pat, '*') || contains(pat, '?')) {
            var simple = true;
            for ch in target { if contains("&;|><\r\n\\$()", ch) || ch == 96 { simple = false; } }
            if !simple { continue; }
        }
        if ends_with(pat, ":*") {
            let prefix = pat[..pat.len - 2];
            if starts_with(target[..], prefix) && (!command || target.len == prefix.len || target[prefix.len] == ' ') { return true; }
        } else if glob(pat, target, reject) { return true; }
    }
    return false;
}

// A project language server may resolve imports or headers other than
// the requested file. It cannot enforce a per-file host read policy.
fn restricted(rules: const u8[:], name: const u8[:]) -> bool {
    for rule in split(rules, '\n') {
        let tool, _, _ = split_once(rule, '(');
        if tool.len > 0 && glob(lowercase(trim(tool)), name, true) { return true; }
    }
    return false;
}

fn extend(denies: u8[>..]&, params: json::Node?) -> bool {
    let extra = json::member(params, "deny");
    guard extra else { return true; }
    let one, ok = json::as_string(extra);
    if !ok && !value::is_array(extra) { return false; }
    let rules = if ok { str("[", value::quoted(one)[..], "]") } else { value::encode(extra) };
    let raw = str("{\"permissionRules\":{\"deny\":", rules[..], "}}");
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let doc, err = json::parse(raw, nodes, buf);
    var allow: u8[>..] = [];
    return err.len == 0 && decode(doc, allow, denies);
}

fn read_denied(rules: const u8[:], workspace: const u8[:], file: const u8[:]) -> bool {
    if rules.len == 0 { return false; }
    let raw = str("{\"file_path\":", value::quoted(file)[..], "}");
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let doc, err = json::parse(raw, nodes, buf);
    return err.len != 0 || matches(rules, "read", true, workspace, doc);
}
