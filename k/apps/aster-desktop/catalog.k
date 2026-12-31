// Skills, spirits, scheduled-task listing, and workspace MCP names for the K Desktop Host.
namespace desktopcatalog;

import std;
import .harnesses;
import os;
import json;
import path;
import crypto;
import uuid;
import aster_os;
import aster_core.config;
import aster_core.config_paths;
import aster_core.store;
import aster_core.store_files;
import aster_core.value;

fn skills(cwd: const u8[:], state: const u8[:], out: u8[>..]&) {
    out.clear();
    out.append("{\"targets\":[");
    var first = true;
    var home: u8[>..] = [];
    home.append(config::home());
    append_skills(home, state, out, first);
    if cwd.len > 0 { append_skills(cwd, state, out, first); }
    out.append("]}");
}

fn append_skills(base: const u8[:], state: const u8[:], out: u8[>..]&, first: bool&) {
    if base.len == 0 { return; }
    append_skill_dir(config::join_path(base, "skills"), out, first);
    append_skill_dir(config::join_path(config::join_path(base, ".agents"), "skills"), out, first);
    if desktopharness::settings(state, "claude").access.skills {
        append_skill_dir(config::join_path(config::join_path(base, ".claude"), "skills"), out, first);
    }
    if desktopharness::settings(state, "codex").access.skills {
        append_skill_dir(config::join_path(config::join_path(base, ".codex"), "skills"), out, first);
    }
    append_skill_dir(config::join_path(config::join_path(base, ".kstudio"), "skills"), out, first);
    append_skill_dir(config::join_path(config::join_path(base, ".aster"), "skills"), out, first);
}

fn append_skill_dir(dir: const u8[:], out: u8[>..]&, first: bool&) {
    var entries: dirscan::Entry[>..] = [];
    if stat_kind(dir, false) != 2 || !dirscan::read(dir, entries) { return; }
    var n = 0;
    for entry in entries {
        if n >= 1024 { break; }
        if entry.kind != 2 { continue; }
        let skill = config::join_path(config::join_path(dir, entry.name), "SKILL.md");
        if stat_kind(skill, false) != 1 { continue; }
        if !first { out.push(','); }
        first = false;
        format(out, "{\"kind\":\"skill\",\"name\":", value::quoted(entry.name)[..],
            ",\"description\":", value::quoted(skill)[..], ",\"insert\":", value::quoted(str("@", skill))[..], "}");
        n++;
    }
}

fn spirits_root(state: const u8[:]) -> u8[>..] {
    return config::join_path(state, "spirits");
}

fn spirit_id_ok(id: const u8[:]) -> bool {
    if id.len != 32 { return false; }
    for c in id {
        let digit = c >= '0' && c <= '9';
        let hex = (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
        if !digit && !hex { return false; }
    }
    return true;
}

fn list_spirits(state: const u8[:], out: u8[>..]&) {
    out.clear();
    out.append("[");
    var first = true;
    let root = spirits_root(state);
    var entries: dirscan::Entry[>..] = [];
    if stat_kind(root, false) == 2 && dirscan::read(root, entries) {
        for entry in entries {
            if entry.kind != 2 || !spirit_id_ok(entry.name) { continue; }
            let cwd = config::join_path(root, entry.name);
            var text: u8[>..] = [];
            if !store::read_bounded(config::join_path(cwd, "AGENTS.md"), 65536, text) { continue; }
            var name = str(entry.name);
            var instructions = str(text[..]);
            if starts_with(text, "# ") {
                let rest = text[2..];
                let title, body, found = split_once(rest, '\n');
                if found { name = str(trim(title)); instructions = str(trim(body)); }
            }
            var revision: u8[>..] = [];
            crypto::sha256_hex(text, revision);
            if !first { out.push(','); }
            first = false;
            format(out, "{\"enabled\":true,\"id\":", value::quoted(entry.name)[..],
                ",\"name\":", value::quoted(name[..])[..],
                ",\"instructions\":", value::quoted(instructions[..])[..],
                ",\"cwd\":", value::quoted(cwd)[..],
                ",\"revision\":", value::quoted(revision[..])[..],
                ",\"taskThreads\":[]}");
        }
    }
    out.append("]");
}

fn spirits(state: const u8[:], params: json::Node?, out: u8[>..]&, message: u8[>..]&) -> bool {
    out.clear(); message.clear();
    let action = value::text(params, "action");
    if action.len == 0 || action == "list" {
        list_spirits(state, out);
        return true;
    }
    if action == "save" {
        let name = trim(value::text(params, "name"));
        if name.len == 0 { message.append("Invalid spirit"); return false; }
        var id: u8[>..] = [];
        let existing = value::text(params, "id");
        if existing.len > 0 {
            if !spirit_id_ok(existing) { message.append("Invalid spirit"); return false; }
            id.append(existing);
        } else {
            uuid::format(uuid::v4(), id);
            var compact: u8[>..] = [];
            for c in id { if c != '-' { compact.push(c); } }
            id.clear(); id.append(compact[..]);
        }
        let root = spirits_root(state);
        if !os::make_dir_all(root) { message.append("Unable to save spirit"); return false; }
        let cwd = config::join_path(root, id[..]);
        if !os::make_dir_all(cwd) { message.append("Unable to save spirit"); return false; }
        let body = str("# ", name, "\n", value::text(params, "instructions"));
        if !store::write_private(config::join_path(cwd, "AGENTS.md"), body) {
            message.append("Unable to save spirit");
            return false;
        }
        list_spirits(state, out);
        return true;
    }
    if action == "remove" {
        let id = value::text(params, "id");
        if !spirit_id_ok(id) { message.append("Invalid spirit"); return false; }
        let cwd = config::join_path(spirits_root(state), id);
        if stat_kind(cwd, false) == 2 { remove_dir_all(cwd); }
        list_spirits(state, out);
        return true;
    }
    if action == "enable" {
        list_spirits(state, out);
        return true;
    }
    message.append("Invalid spirit");
    return false;
}

fn tasks_file(state: const u8[:]) -> u8[>..] {
    return config::join_path(state, "desktop-tasks.json");
}

fn with_field(out: u8[>..]&, task: json::Node?, name: const u8[:], encoded: const u8[:]) {
    guard task else { return; }
    format(out, "{", value::quoted(name)[..], ":", encoded);
    json::each(task) { field =>
        if field.key != name {
            format(out, ",", value::quoted(field.key)[..], ":");
            value::write(out, field);
        }
    }
    out.push('}');
}

fn tasks(state: const u8[:], params: json::Node?, out: u8[>..]&, message: u8[>..]&) -> bool {
    out.clear(); message.clear();
    let action = value::text(params, "action");
    var raw: u8[>..] = [];
    if !store::read_bounded(tasks_file(state), 1048576, raw) || raw.len < 2 { raw.append("[]"); }
    var stored = str(raw[..]);
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let list, err = json::parse(stored, nodes, decoded);
    let valid = err.len == 0 && value::is_array(list);
    if action.len == 0 || action == "list" {
        format(out, "{\"savedId\":null,\"tasks\":", if valid { stored[..] } else { "[]" }, "}");
        return true;
    }
    if action == "save" {
        let task = json::member(params, "task");
        if !task { message.append("Invalid task"); return false; }
        var id = str(value::text(task, "id"));
        if id.len == 0 {
            var fresh: u8[>..] = [];
            uuid::format(uuid::v4(), fresh);
            id = str(fresh[..]);
        }
        var next: u8[>..] = [];
        next.append("[");
        var first = true;
        var replaced = false;
        if valid {
            guard list else { message.append("Invalid task"); return false; }
            json::each(list) { item =>
                if !first { next.push(','); }
                first = false;
                if value::text(item, "id") == id[..] {
                    next.append(value::encode(task));
                    replaced = true;
                } else {
                    next.append(value::encode(item));
                }
            }
        }
        if !replaced {
            if !first { next.push(','); }
            var encoded = value::encode(task);
            if value::text(task, "id").len == 0 {
                next.append("{\"id\":"); next.append(value::quoted(id[..])); next.append(",");
                if encoded.len > 1 { next.append(encoded[1..]); }
            } else {
                next.append(encoded);
            }
        }
        next.append("]");
        if !store::private_dir(state) || !store::write_private(tasks_file(state), next) {
            message.append("Unable to save task");
            return false;
        }
        format(out, "{\"savedId\":", value::quoted(id[..])[..], ",\"tasks\":", next[..], "}");
        return true;
    }
    if action == "delete" || action == "pause" {
        let id = value::text(params, "id");
        var next: u8[>..] = [];
        next.append("[");
        var first = true;
        if valid {
            guard list else { message.append("Invalid task"); return false; }
            json::each(list) { item =>
                if action != "delete" || value::text(item, "id") != id {
                    if !first { next.push(','); }
                    first = false;
                    next.append(value::encode(item));
                }
            }
        }
        next.append("]");
        store::write_private(tasks_file(state), next);
        format(out, "{\"savedId\":null,\"tasks\":", next[..], "}");
        return true;
    }
    if action == "run" {
        message.append("Scheduled task runs are not available on the K Desktop Host");
        return false;
    }
    message.append("Invalid task");
    return false;
}

fn connectors(out: u8[>..]&) {
    out.clear();
    out.append("{\"connectors\":[]}");
}
