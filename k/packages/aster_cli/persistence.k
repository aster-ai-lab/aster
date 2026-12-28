// The CLI index is distinct from ACP's authoritative session history.
namespace projection;
import std;
import os;
import uuid;
import time;
import json;
import aster_os;
import aster_json;
import aster_core.store_files;
import aster_core.config_paths;
import aster_acp_client.session_selection;
import aster_acp_client;

root struct Journal {
    directory: u8[>..] = [],
    summary: u8[>..] = [],
    updates: u8[>..] = [],
    lock: u64 = 0,
}

fn stamp() -> u8[>..] {
    let now = time::wall_ns();
    var utc: u8[>..] = [];
    if !time::format_rfc3339(now / 1000000000, utc) { return utc; }
    utc.resize(utc.len - 1, 0);
    let fraction = str(1000000 + (now % 1000000000) / 1000);
    format(utc, ".", fraction[1..], "Z");
    return utc;
}

// The interactive pager owns only the summary. ACP stores the transcript.
fn interactive(client: const acpclient::Client&, directory: const u8[:], selection_changed: bool = false) -> bool {
    if !client.paired || !client.aster { return true; }
    var work: u8[>..] = [];
    if !realpath(directory, work) { return false; }
    var journal = Journal { .. };
    defer { if journal.lock != 0 { filelock::release(journal.lock); } }
    if !begin(journal, client, work, null) { return false; }
    return !selection_changed || patch(journal, "", false, client.current_model, client.effort);
}

fn session_directory(work: const u8[:], sid: const u8[:], directory: u8[>..]&, create: bool) -> bool {
    let _, valid = uuid::parse(sid);
    if !valid { return false; }
    let home = store::product_home();
    let root = config::join_path(home, "sessions");
    let name, hashed = folder(work);
    let workspace = config::join_path(root, name);
    directory.append(config::join_path(workspace, sid));
    if create {
        if !store::private_dir(home) || !store::private_dir(root) || !chmod(root, 448) ||
            !store::private_dir(workspace) || !chmod(workspace, 448) ||
            !store::private_dir(directory) || !chmod(directory, 448) { return false; }
    } else if stat_kind(home, false) != 2 || stat_kind(root, false) != 2 ||
              stat_kind(workspace, false) != 2 || stat_kind(directory, false) != 2 { return false; }
    if hashed {
        let marker = config::join_path(workspace, ".cwd");
        var data: u8[>..] = [];
        if create && stat_kind(marker, false) == 0 && !store::write_private(marker, work) { return false; }
        if !store::read_bounded(marker, 4096, data) || data[..] != work { return false; }
    }
    return true;
}

fn begin(journal: Journal&, client: const acpclient::Client&, work: const u8[:], blocks: json::Node?) -> bool {
    if !client.paired || !client.aster { return true; }
    let sid = client.session[..];
    if !session_directory(work, sid, journal.directory, true) { return false; }
    let lock = config::join_path(journal.directory, "summary.json.lock");
    if stat_kind(lock, false) == 0 && !append_file(lock, "") { return false; }
    journal.lock = filelock::acquire(lock, true);
    if journal.lock == 0 { return false; }
    journal.summary.append(config::join_path(journal.directory, "summary.json"));
    journal.updates.append(config::join_path(journal.directory, "updates.jsonl"));
    let model = value::quoted(client.current_model);
    if stat_kind(journal.summary, false) == 0 {
        let created = stamp();
        if created.len == 0 || stat_kind(journal.updates, false) != 0 { return false; }
        var initial_effort: u8[>..] = [];
        // An untouched setting inherits the profile on resume. Only an explicit
        // reset in patch() should persist a request for the model default.
        if client.interactive && client.effort.len > 0 {
            format(initial_effort, ",\"reasoning_effort\":", value::quoted(client.effort)[..]);
        }
        let data = str("{\"info\":{\"id\":", value::quoted(sid)[..], ",\"cwd\":", value::quoted(work)[..],
            "},\"session_summary\":", model[..], ",\"created_at\":\"", created[..],
            "\",\"updated_at\":\"", created[..], "\",\"num_messages\":0,\"num_chat_messages\":0,\"current_model_id\":",
            model[..], initial_effort[..], ",\"next_trace_turn\":0,\"chat_format_version\":1,",
            if client.interactive { "" } else { "\"session_kind\":\"headless\"," }, "\"grok_home\":",
            value::quoted(store::product_home())[..], ",\"generated_title\":", model[..], ",\"sandbox_profile\":",
            value::quoted(client.sandbox_profile)[..], "}");
        if !store::write_private(journal.summary, data) { return false; }
    }
    var data: u8[>..] = [];
    if !store::read_bounded(journal.summary, 4194304, data) { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let root_node, err = json::parse(data, nodes, strings);
    let info = json::member(root_node, "info");
    if err.len != 0 || value::text(info, "id") != sid || value::text(info, "cwd") != work { return false; }
    if client.interactive { return true; }
    let kind = stat_kind(journal.updates, false);
    if kind == 0 {
        if !store::write_private(journal.updates, "") { return false; }
    } else if kind != 1 { return false; }
    guard blocks else { return false; }
    json::each(blocks) { part =>
        let params = str("{\"sessionId\":", value::quoted(sid)[..],
            ",\"update\":{\"sessionUpdate\":\"user_message_chunk\",\"content\":", value::encode(part)[..], "}}");
        if !append(journal, params) { return false; }
    }
    return true;
}

fn record(journal: const Journal&, client: const acpclient::Client&, params: json::Node?) -> bool {
    if journal.lock == 0 || value::text(params, "sessionId") != client.session[..] ||
        value::text(json::member(params, "_meta"), "promptId") != client.prompt_id[..] { return true; }
    return append(journal, value::encode(params));
}

fn append(journal: const Journal&, params: const u8[:]) -> bool {
    let entry = str("{\"timestamp\":", time::now_unix(), ",\"method\":\"session/update\",\"params\":", params, "}\n");
    return append_file(journal.updates, entry) && patch(journal, "", true);
}

enum TitleEdit { Hint, Manual, Automatic }

fn rename(client: const acpclient::Client&, directory: const u8[:], title: const u8[:], automatic: bool) -> bool {
    var work: u8[>..] = [];
    if !client.paired || !client.aster || !client.interactive || !realpath(directory, work) { return false; }
    var journal = Journal { .. };
    defer { if journal.lock != 0 { filelock::release(journal.lock); } }
    return begin(journal, client, work, null) && patch(journal, title, false, "", "", if automatic { TitleEdit.Automatic } else { TitleEdit.Manual });
}

fn patch(journal: const Journal&, title: const u8[:], increment: bool,
         model: const u8[:] = "", effort: const u8[:] = "", edit: TitleEdit = .Hint) -> bool {
    var data: u8[>..] = [];
    if !store::read_bounded(journal.summary, 4194304, data) { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let summary, error = json::parse(data, nodes, strings);
    guard summary else { return false; }
    let count = value::number(summary, "num_messages", -1);
    if error.len != 0 || count < 0 || count == 9223372036854775807 { return false; }
    let replace_title = title.len > 0 && (edit != .Hint || !value::flag(summary, "title_is_manual"));
    if !replace_title && !increment && model.len == 0 { return true; }
    let now = stamp();
    if now.len == 0 { return false; }
    var out = str("{\"updated_at\":\"", now[..], "\",\"last_active_at\":\"", now[..],
        "\",\"num_messages\":", count + (if increment { 1 } else { 0 }));
    if replace_title { format(out, ",\"generated_title\":", value::quoted(title)[..]); }
    if edit != .Hint { format(out, ",\"title_is_manual\":", if edit == .Manual { "true" } else { "false" }); }
    if model.len > 0 {
        format(out, ",\"current_model_id\":", value::quoted(model)[..]);
        if effort.len > 0 { format(out, ",\"reasoning_effort\":", value::quoted(effort)[..]); }
        else { out.append(",\"reasoning_effort_uses_default\":true"); }
    }
    json::each(summary) { field =>
        let changed = model.len > 0 && (field.key == "current_model_id" || field.key == "reasoning_effort" ||
            field.key == "reasoning_effort_uses_default");
        if !changed && field.key != "updated_at" && field.key != "last_active_at" && field.key != "num_messages" &&
           (!replace_title || field.key != "generated_title") && (edit == .Hint || field.key != "title_is_manual") {
            out.push(',');
            json::format_key(out, field.key);
            value::write(out, field);
        }
    }
    out.push('}');
    return store::write_private(journal.summary, out);
}
