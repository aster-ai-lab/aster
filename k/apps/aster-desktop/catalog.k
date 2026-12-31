// Skills, spirits, scheduled-task listing, and workspace MCP names for the K Desktop Host.
namespace desktopcatalog;

import std;
import time;
import .schedule;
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

fn persist_tasks(state: const u8[:], list: const u8[:]) -> bool {
    let data = str("{\"offset\":", desktopschedule::local_offset(), ",\"tasks\":", list, "}");
    return data.len <= 1048576 && store::private_dir(state) && store::write_private(tasks_file(state), data);
}

fn read_tasks(state: const u8[:], out: u8[>..]&) -> bool {
    let file = tasks_file(state);
    if stat_kind(file, false) == 0 { out.append("[]"); return true; }
    var raw: u8[>..] = [];
    if !store::read_bounded(file, 1048576, raw) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(raw, nodes, decoded);
    guard root else { return false; }
    if err.len > 0 { return false; }
    let legacy = value::is_array(root);
    let list = if legacy { root } else { json::member(root, "tasks") };
    guard list else { return false; }
    if !value::is_array(list) { return false; }
    let offset = desktopschedule::local_offset();
    let changed = !legacy && value::number(root, "offset") != offset;
    out.push('[');
    json::each(list) { item =>
        if out.len > 1 { out.push(','); }
        let rule = value::text(item, "expression");
        if legacy {
            // Earlier hosts stored unvalidated drafts without dispatching them.
            with_field(out, item, "paused", "true");
        } else if changed && value::number(item, "nextRun") > 0 && rule.len > 0 && value::text(item, "repeat") != "interval" {
            let due = desktopschedule::deadline(item, time::wall_ns() / 1000000, true, offset);
            if due <= 0 { return false; }
            with_field(out, item, "nextRun", str(due)[..]);
        } else { value::write(out, item); }
    }
    out.push(']');
    return !changed || persist_tasks(state, out[..]);
}

fn due_task(state: const u8[:], at: i64, id: u8[>..]&) {
    var raw: u8[>..] = [];
    if !read_tasks(state, raw) { return; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let list, err = json::parse(raw, nodes, decoded);
    guard list else { return; }
    if err.len > 0 { return; }
    json::each(list) { item =>
        let paused, valid = json::as_bool(json::member(item, "paused"));
        let due = value::number(item, "nextRun");
        let left = value::number(item, "remainingRuns", -1);
        if valid && !paused && due > 0 && due <= at && (!json::member(item, "remainingRuns") || left > 0) {
            id.append(value::text(item, "id"));
            return;
        }
    }
}

fn saved_task(out: u8[>..]&, task: json::Node?, id: const u8[:], previous: json::Node?, due: i64) {
    guard task else { return; }
    format(out, "{\"nextRun\":", due, ",\"id\":", value::quoted(id)[..], ",\"failed\":false,\"threadId\":");
    if previous {
        value::write(out, json::member(previous, "threadId"));
        out.append(",\"runs\":");
        value::write(out, json::member(previous, "runs"));
    } else {
        out.append("null,\"runs\":[]");
    }
    json::each(task) { field =>
        if field.key != "id" && field.key != "nextRun" && field.key != "failed" && field.key != "threadId" && field.key != "runs" {
            format(out, ",", value::quoted(field.key)[..], ":");
            value::write(out, field);
        }
    }
    out.push('}');
}

// Prepare both outputs before launching. The dispatcher persists the record only
// after checking harness availability and reserving a live thread slot.
fn prepare_run(state: const u8[:], id: const u8[:], native_id: const u8[:], start: u8[>..]&, next: u8[>..]&, automatic: bool = false, failed: bool = false) -> bool {
    var raw: u8[>..] = [];
    if id.len == 0 || !read_tasks(state, raw) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let list, err = json::parse(raw, nodes, decoded);
    guard list else { return false; }
    if err.len > 0 || !value::is_array(list) { return false; }
    next.push('[');
    json::each(list) { task =>
        if next.len > 1 { next.push(','); }
        if value::text(task, "id") != id {
            value::write(next, task);
        } else {
            let agent = value::text(task, "agentId");
            let cwd = value::text(task, "cwd");
            let title = trim(value::text(task, "title"));
            let prompt = value::text(task, "prompt");
            let model = value::text(task, "model");
            let plan, valid = json::as_bool(json::member(task, "planOnly"));
            let requested = value::text(task, "executionMode");
            let mode = if valid && plan { "plan" } else if requested.len > 0 { requested } else { "default" };
            if !failed {
                if start.len > 0 || agent.len == 0 || title.len == 0 || title.len > 512 || trim(prompt).len == 0 ||
                    prompt.len > 32768 || model.len > 512 || cwd.len > 4096 || (cwd.len > 0 && stat_kind(cwd, false) != 2) ||
                    (agent != "aster" && (requested.len > 0 || plan)) ||
                    (mode != "default" && mode != "plan" && mode != "auto" && mode != "yolo") { return false; }
                format(start, "{\"agentId\":", value::quoted(agent)[..], ",\"cwd\":", value::quoted(cwd)[..],
                    ",\"title\":", value::quoted(title)[..], ",\"content\":[{\"type\":\"text\",\"text\":", value::quoted(prompt)[..],
                    "}],\"options\":{\"model\":", value::quoted(model)[..], ",\"mode\":", value::quoted(mode)[..], "}}");
            }
            let at = time::wall_ns() / 1000000;
            let tid = if failed { str("null") } else { value::quoted(str(agent, ":", native_id)[..]) };
            next.push('{');
            if automatic {
                let due = desktopschedule::deadline(task, at, false, desktopschedule::local_offset());
                let left = value::number(task, "remainingRuns", -1);
                if left > 0 { format(next, "\"remainingRuns\":", left - 1, ","); }
                if due > 0 && left != 1 { format(next, "\"nextRun\":", due, ","); }
                else { next.append("\"nextRun\":null,"); }
            }
            format(next, "\"threadId\":", tid[..], ",\"failed\":", failed, ",\"runs\":[{\"at\":", at,
                ",\"manual\":", !automatic, ",\"threadId\":", tid[..], "}");
            var count = 1;
            let runs = json::member(task, "runs");
            if runs && value::is_array(runs) {
                json::each(runs) { run =>
                    if count < 30 {
                        next.push(',');
                        value::write(next, run);
                        count++;
                    }
                }
            }
            next.push(']');
            json::each(task) { field =>
                if (!automatic || (field.key != "nextRun" && field.key != "remainingRuns")) && field.key != "threadId" && field.key != "runs" && field.key != "failed" {
                    format(next, ",", value::quoted(field.key)[..], ":");
                    value::write(next, field);
                }
            }
            next.push('}');
        }
    }
    next.push(']');
    return (failed || start.len > 0) && next.len <= 1048576;
}

fn tasks(state: const u8[:], params: json::Node?, out: u8[>..]&, message: u8[>..]&) -> bool {
    out.clear(); message.clear();
    let action = value::text(params, "action");
    var raw: u8[>..] = [];
    if !read_tasks(state, raw) { message.append("Unable to read tasks"); return false; }
    var stored = str(raw[..]);
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let list, err = json::parse(stored, nodes, decoded);
    guard list else { message.append("Invalid task store"); return false; }
    if err.len > 0 || !value::is_array(list) { message.append("Invalid task store"); return false; }
    if action.len == 0 || action == "list" {
        format(out, "{\"savedId\":null,\"tasks\":", stored[..], "}");
        return true;
    }
    if action == "save" {
        let task = json::member(params, "task");
        if !value::is_object(task) { message.append("Invalid task"); return false; }
        let due = desktopschedule::deadline(task, time::wall_ns() / 1000000, true, desktopschedule::local_offset());
        let _, valid = json::as_bool(json::member(task, "paused"));
        let title = value::text(task, "title");
        let prompt = value::text(task, "prompt");
        let left = value::number(task, "remainingRuns");
        if json::member(task, "remainingRuns") && (left < 1 || left > 525600 || value::text(task, "repeat") == "once") {
            message.append("Invalid task or start time"); return false;
        }
        if due <= 0 || !valid || trim(title).len == 0 || title.len > 512 || trim(prompt).len == 0 || prompt.len > 32768 {
            message.append("Invalid task or start time"); return false;
        }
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
        var count = 0;
        json::each(list) { item =>
            count++;
            if !first { next.push(','); }
            first = false;
            if value::text(item, "id") == id[..] {
                saved_task(next, task, id[..], item, due);
                replaced = true;
            } else { value::write(next, item); }
        }
        if !replaced {
            if count >= 100 { message.append("Task limit reached"); return false; }
            if value::text(task, "id").len > 0 { message.append("Task not found"); return false; }
            if !first { next.push(','); }
            saved_task(next, task, id[..], null, due);
        }
        next.append("]");
        if !persist_tasks(state, next[..]) {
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
        let paused, valid = json::as_bool(json::member(params, "paused"));
        if id.len == 0 || (action == "pause" && !valid) { message.append("Invalid task update"); return false; }
        var found = false;
        json::each(list) { item =>
            let matches = value::text(item, "id") == id;
            if matches { found = true; }
            if !matches || action != "delete" {
                if !first { next.push(','); }
                first = false;
                if matches { with_field(next, item, "paused", if paused { "true" } else { "false" }); }
                else { value::write(next, item); }
            }
        }
        if !found { message.append("Task not found"); return false; }
        next.append("]");
        if !persist_tasks(state, next[..]) { message.append("Unable to update task"); return false; }
        format(out, "{\"savedId\":null,\"tasks\":", next[..], "}");
        return true;
    }
    message.append("Invalid task");
    return false;
}

fn connectors(out: u8[>..]&) {
    out.clear();
    out.append("{\"connectors\":[]}");
}
