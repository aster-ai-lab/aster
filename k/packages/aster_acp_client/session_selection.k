// Shared by the pager and the paired client. Resolve the selection only
// after the session ID is known, including when continuing the latest session.
namespace projection;
import std;
import os;
import path;
import url;
import uuid;
import hex;
import crypto.blake3;
import json;
import aster_json;
import aster_core.store_files;
import aster_core.config_paths;
import aster_core.capability;

fn folder(work: const u8[:]) -> u8[>..], bool {
    var name: u8[>..] = [];
    url::percent_encode(work, name);
    if name.len <= 255 { return name, false; }
    name.clear();
    var dash = false;
    for c in path::base(work) {
        if !ascii::is_alnum(c) { dash = name.len != 0; continue; }
        if dash { name.push('-'); dash = false; }
        if name.len >= 40 { break; }
        name.push(c);
        if name.len == 40 { break; }
    }
    if name.len == 0 { name.append("workspace"); }
    to_lower(name[..]);
    name.push('-');
    let hash = blake3::sum256(work);
    hex::encode(name, hash[..8]);
    return name, true;
}

fn available(work: const u8[:], sid: const u8[:]) -> bool {
    let name, _ = folder(work);
    let root = config::join_path(store::product_home(), "sessions");
    return stat_kind(config::join_path(config::join_path(root, name), sid), false) == 0;
}

// A persisted effort belongs to the exact saved model. An explicit model
// override must not inherit another provider's effort on --resume.
fn selection(directory: const u8[:], sid: const u8[:], model: u8[>..]&, effort: u8[>..]&, profile: u8[>..]&) {
    let _, valid = uuid::parse(sid);
    var work: u8[>..] = [];
    if !valid || !realpath(directory, work) { return; }
    let name, _ = folder(work);
    let root = config::join_path(store::product_home(), "sessions");
    let folder_path = config::join_path(config::join_path(root, name), sid);
    var data: u8[>..] = [];
    if !store::read_bounded(config::join_path(folder_path, "summary.json"), 4194304, data) { return; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let summary, err = json::parse(data, nodes, strings);
    let info = json::member(summary, "info");
    if err.len > 0 || value::text(info, "id") != sid || value::text(info, "cwd") != work[..] { return; }
    profile.append(value::text(summary, "sandbox_profile"));
    let saved = value::text(summary, "current_model_id");
    for c in saved { if c < 32 || c == 127 { return; } }
    if !contains(saved, '/') || (model.len > 0 && model[..] != saved) { return; }
    if model.len == 0 { model.append(saved); }
    if effort.len == 0 {
        let level = value::text(summary, "reasoning_effort");
        if config::effort_budget(level) > 0 { effort.append(level); }
        else if value::flag(summary, "reasoning_effort_uses_default") { effort.append("default"); }
    }
}
