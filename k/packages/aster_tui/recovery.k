// Session-owned editor state. Unsent input must never enter the ACP history.
namespace tui;
import std;
import os;
import json;
import aster_json;
import aster_core.store_files;
import aster_core.config_paths;
import aster_cli.persistence;
import .editor;

fn empty_items(node: json::Node?, key: const u8[:]) -> bool {
    let items = json::member(node, key);
    guard items else { return false; }
    return value::is_array(items) && !items.first;
}

fn null_member(node: json::Node?, key: const u8[:]) -> bool {
    let item = json::member(node, key);
    guard item else { return false; }
    match item.val {
        Null => { return true; },
        _ => { return false; },
    }
}

// A richer context (images, chips, skill payloads, stash) cannot be flattened
// into editable text. Leave that file intact, including on a later clean exit.
fn decode_unsent(data: const u8[:], draft: Editor&, queued: u8[>..]&, breaks: i64[>..]&) -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let saved, err = json::parse(data, nodes, decoded);
    if err.len != 0 || !value::fields(saved, " schema contexts ") || value::number(saved, "schema") != 1 { return false; }
    let contexts = json::member(saved, "contexts");
    guard contexts else { return false; }
    if !value::is_array(contexts) { return false; }
    let context = contexts.first;
    guard context else { return false; }
    if context.next || !value::fields(context, " queue prompt mode edit before_edit stash ") ||
       value::text(context, "mode") != "Normal" || value::text(context, "edit") != "Normal" ||
       !null_member(context, "before_edit") || !null_member(context, "stash") { return false; }
    let prompt = json::member(context, "prompt");
    let text, valid = json::as_string(json::member(prompt, "text"));
    let cursor = value::number(prompt, "cursor", -1);
    if !value::fields(prompt, " text cursor images chip_elements image_counter ") ||
       !empty_items(prompt, "images") || !empty_items(prompt, "chip_elements") ||
       value::number(prompt, "image_counter", -1) != 0 || !valid || cursor < 0 || cursor > text.len ||
       (cursor < text.len && text[cursor] & 192 == 128) { return false; }
    let rows = json::member(context, "queue");
    guard rows else { return false; }
    if !value::is_array(rows) { return false; }
    var messages: u8[>..] = [];
    var offsets: i64[>..] = [];
    json::each(rows) { row =>
        let body = value::text(row, "text");
        let skill, has_skill = json::as_bool(json::member(row, "display_as_skill"));
        if !value::fields(row, " id text kind wire_blocks images display_as_skill skill_token_ranges chip_elements combined_texts ") ||
           value::number(row, "id", -1) < 0 || body.len == 0 || value::text(row, "kind") != "Prompt" ||
           !null_member(row, "wire_blocks") || !empty_items(row, "images") || skill || !has_skill ||
           !empty_items(row, "skill_token_ranges") || !empty_items(row, "chip_elements") ||
           !empty_items(row, "combined_texts") { return false; }
        var entry = Editor { .. };
        if !edit_insert(entry, body) { return false; }
        if messages.len > 0 { offsets.push(messages.len); }
        messages.append(body);
    }
    var restored = Editor { .. };
    if !edit_insert(restored, text) { return false; }
    draft.text.append(restored.text[..]);
    draft.cursor = cursor;
    queued.append(messages[..]);
    for offset in offsets { breaks.push(offset); }
    return true;
}

fn encode_unsent(text: const u8[:], cursor: i64, queued: const u8[:], breaks: const i64[:]) -> u8[>..] {
    var out = str("{\"schema\":1,\"contexts\":[{\"queue\":[");
    if queued.len > 0 {
        var start = 0;
        for i in breaks.len + 1 {
            let end = if i < breaks.len { breaks[i] } else { queued.len };
            if i > 0 { out.push(','); }
            format(out, "{\"id\":", i, ",\"text\":", value::quoted(queued[start..end])[..],
                ",\"kind\":\"Prompt\",\"wire_blocks\":null,\"images\":[],\"display_as_skill\":false,",
                "\"skill_token_ranges\":[],\"chip_elements\":[],\"combined_texts\":[]}");
            start = end;
        }
    }
    format(out, "],\"prompt\":{\"text\":", value::quoted(text)[..], ",\"cursor\":", cursor,
        ",\"images\":[],\"chip_elements\":[],\"image_counter\":0},\"mode\":\"Normal\",",
        "\"edit\":\"Normal\",\"before_edit\":null,\"stash\":null}]}");
    return out;
}

fn load_unsent(directory: const u8[:], owner: const u8[:], draft: Editor&,
               queued: u8[>..]&, breaks: i64[>..]&) -> bool {
    var work: u8[>..] = [];
    var folder: u8[>..] = [];
    if !realpath(directory, work) || !projection::session_directory(work, owner, folder, false) { return true; }
    let file = config::join_path(folder, "unsent-input.json");
    if stat_kind(file, false) == 0 { return true; }
    var data: u8[>..] = [];
    return draft.text.len == 0 && store::read_bounded(file, store::MAX_HISTORY, data) &&
        decode_unsent(data, draft, queued, breaks);
}

fn save_unsent(directory: const u8[:], owner: const u8[:], text: const u8[:], cursor: i64,
               queued: const u8[:], breaks: const i64[:]) -> bool {
    var work: u8[>..] = [];
    var folder: u8[>..] = [];
    let empty = text.len == 0 && queued.len == 0;
    if !realpath(directory, work) || !projection::session_directory(work, owner, folder, !empty) { return empty; }
    let file = config::join_path(folder, "unsent-input.json");
    if empty {
        let kind = stat_kind(file, false);
        return kind == 0 || (kind == 1 && delete_file(file));
    }
    let data = encode_unsent(text, cursor, queued, breaks);
    return data.len <= store::MAX_HISTORY && store::write_private(file, data);
}
