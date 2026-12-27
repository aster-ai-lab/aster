// Read only the literal Rhai metadata declaration. Never evaluate project
// scripts while browsing, and never derive the workflow identity from a path.
import std;
import os;
import aster_core;
import aster_os;
import .resource_list;

struct WorkflowInfo {
    name: u8[..128] = "",
    description: u8[..512] = "",
    usage: u8[..512] = "",
    begin: i64 = 0,
}

fn workflow_token(input: acl::Scanner&) -> acl::Token {
    let raw = input.source;
    while input.at < raw.len {
        let c = raw[input.at];
        if c == ' ' || c == '\n' || c == '\r' || c == '\t' { input.at++; continue; }
        if c == '/' && input.at + 1 < raw.len && raw[input.at + 1] == '/' {
            while input.at < raw.len && raw[input.at] != '\n' { input.at++; }
            continue;
        }
        if c == '#' && input.at + 1 < raw.len && raw[input.at + 1] == '{' {
            input.at += 2;
            return acl::Token { tag: '{', raw: "#{", .. };
        }
        break;
    }
    return acl::next(input);
}

fn skip_metadata(input: acl::Scanner&, start: acl::Token) -> bool {
    if start.tag == 's' || start.tag == 'w' { return true; }
    if start.tag != '[' && start.tag != '{' { return false; }
    var stack: u8[..32] = "";
    stack.push(start.tag);
    while stack.len > 0 {
        let t = workflow_token(input);
        if t.tag == 0 || t.tag == '!' { return false; }
        if t.tag == '[' || t.tag == '{' {
            if stack.len == stack.cap { return false; }
            stack.push(t.tag);
        }
        if (t.tag == ']' && stack.pop() != '[') || (t.tag == '}' && stack.pop() != '{') { return false; }
    }
    return true;
}

fn workflow_info(raw: const u8[:], info: WorkflowInfo&) -> bool {
    var input = acl::Scanner { source: raw, .. };
    let declaration = workflow_token(input);
    if (declaration.raw != "let" && declaration.raw != "const") || workflow_token(input).raw != "meta" ||
       workflow_token(input).tag != '=' || workflow_token(input).raw != "#{" { return false; }
    var seen: u8[>..] = [];
    loop {
        let field = workflow_token(input);
        if field.tag == '}' { break; }
        var key: u8[>..] = [];
        if !acl::string_value(field, key) || !plugin::segment(key) || key.len > 128 ||
           workflow_token(input).tag != ':' || seen.len > 4096 { return false; }
        let label = str(" ", key[..], " ");
        if find(seen, label) >= 0 { return false; }
        seen.append(label[..]);
        let v = workflow_token(input);
        if key[..] == "name" || key[..] == "description" || key[..] == "when_to_use" {
            var text: u8[>..] = [];
            if v.tag != 's' || !acl::string_value(v, text) || text.len > 512 { return false; }
            if key[..] == "name" {
                if !plugin::segment(text) || text.len > info.name.cap || !ascii::is_alnum(text[0]) { return false; }
                info.name.append(text[..]);
            } else if key[..] == "description" { info.description.append(text[..]); }
            else { info.usage.append(text[..]); }
        } else if !skip_metadata(input, v) { return false; }
        let end = workflow_token(input);
        if end.tag == '}' { break; }
        if end.tag != ',' { return false; }
    }
    if info.name.len == 0 || workflow_token(input).raw != ";" || trim(raw[input.at..]).len == 0 { return false; }
    info.begin = input.at;
    return true;
}

fn saved_workflows(run: const agent::Run&, rows: ResourceList&, seen: u8[>..]&, wanted: const u8[:],
                    script: u8[>..]&) -> i64 {
    var enabled: u8[>..] = [];
    if env("GROK_WORKFLOWS", enabled) && enabled[..] == "0" { return -1; }
    let home = config::home();
    var remaining = 8388608;
    for index in 2 {
        let base = if index == 0 { run.workspace[..] } else { home[..] };
        var files: dirscan::Entry[>..] = [];
        if !catalog_directory(run, base, ".aster/workflows", files) { continue; }
        for file in files {
            if file.kind != 1 || !ends_with(file.name[..], ".rhai") || !plugin::segment(file.name) { continue; }
            let relative = str(".aster/workflows/", file.name[..]);
            var raw: u8[>..] = [];
            if !catalog_file(run, base, relative, raw) { continue; }
            remaining -= raw.len;
            if remaining < 0 { rows.truncated = true; return -1; }
            var info = WorkflowInfo { .. };
            if !workflow_info(raw, info) { continue; }
            let key = str("\n", info.name[..], "\n");
            if find(seen, key) >= 0 { continue; }
            if wanted.len > 0 {
                if wanted != info.name[..] { continue; }
                script.append(raw[..]);
                return info.begin;
            }
            seen.append(key[..]);
            resource_row(rows, info.name, str(if index == 0 { "project  " } else { "user  ~/" }, relative[..],
                "  ", info.description[..], "  ", info.usage[..]));
        }
    }
    return -1;
}
