// ACL scanner. Values are decoded only when projecting trusted settings.
namespace acl;
import std;
import json;
import os;

struct Token {
    tag: u8 = 0,
    raw: const u8[:] = "",
}

struct Scanner {
    source: const u8[:],
    at: i64 = 0,
}

fn next(input: Scanner&) -> Token {
    let s = input.source;
    while input.at < s.len {
        let c = s[input.at];
        if c == '#' || (c == '/' && input.at + 1 < s.len && s[input.at + 1] == '/') {
            while input.at < s.len && s[input.at] != '\n' { input.at++; }
            continue;
        }
        if c == ' ' || c == '\n' || c == '\r' || c == '\t' { input.at++; continue; }
        let start = input.at;
        input.at++;
        if c == '"' || c == '\'' {
            while input.at < s.len {
                let b = s[input.at];
                input.at++;
                if b == c { return Token { tag: 's', raw: s[start..input.at] }; }
                if b == '\\' && input.at < s.len { input.at++; }
            }
            return Token { tag: '!', .. };
        }
        if ascii::is_alnum(c) || c == '_' || c == '-' || c == '.' {
            while input.at < s.len {
                let b = s[input.at];
                if !ascii::is_alnum(b) && b != '_' && b != '-' && b != '.' { break; }
                input.at++;
            }
            return Token { tag: 'w', raw: s[start..input.at] };
        }
        if contains("{}[](),:=+", c) { return Token { tag: c, raw: s[start..input.at] }; }
        return Token { tag: '!', raw: s[start..input.at] };
    }
    return Token { .. };
}

fn string_value(t: Token, out: u8[>..]&) -> bool {
    if t.tag == 'w' { out.append(t.raw); return true; }
    if t.tag != 's' || t.raw.len < 2 { return false; }
    if t.raw[0] == '\'' {
        var i = 1;
        while i < t.raw.len - 1 {
            if t.raw[i] == '\\' && i + 1 < t.raw.len - 1 { i++; }
            out.push(t.raw[i]);
            i++;
        }
        return true;
    }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let data, err = json::parse(t.raw, nodes, decoded);
    let s, ok = json::as_string(data);
    if err.len != 0 || !ok { return false; }
    out.append(s);
    return true;
}

fn group(input: Scanner&, start: u8) -> bool {
    var stack: u8[..64] = [];
    stack.push(start);
    while stack.len > 0 {
        let t = next(input);
        if t.tag == 0 || t.tag == '!' { return false; }
        if t.tag == '(' || t.tag == '[' || t.tag == '{' {
            if stack.len >= stack.cap { return false; }
            stack.push(t.tag);
        } else if t.tag == ')' || t.tag == ']' || t.tag == '}' {
            let prev = stack.pop();
            if (t.tag == ')' && prev != '(') || (t.tag == '}' && prev != '{') || (t.tag == ']' && prev != '[') { return false; }
        }
    }
    return true;
}

fn scalar(input: Scanner&, trusted: bool, out: u8[>..]&) -> bool {
    let t = next(input);
    if t.tag == '[' || t.tag == '{' { return group(input, t.tag); }
    if t.tag == 'w' && t.raw == "env" {
        if next(input).tag != '(' { return false; }
        var name: u8[>..] = [];
        if !string_value(next(input), name) || next(input).tag != ')' { return false; }
        if trusted && name.len > 0 && name.len <= 255 && !contains(name[..], 0) { env(name, out); }
        return true;
    }
    return string_value(t, out);
}
