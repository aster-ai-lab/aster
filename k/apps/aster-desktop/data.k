namespace desktopdata;

import std;
import json;
import aster_core.session_catalog;
import aster_core.value;

fn list_threads(cwd: const u8[:], state: const u8[:], out: u8[>..]&) -> bool {
    var query = inventory::Query { shell: false, limit: 100, .. };
    var sessions: u8[>..] = [];
    if !inventory::list(state, cwd, query, sessions) { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let root, err = json::parse(sessions, nodes, strings);
    if err.len > 0 { return false; }
    let entries = json::member(root, "sessions");
    guard entries else { return false; }
    if !value::is_array(entries) { return false; }
    out.append("{\"threads\":[");
    var first = true;
    json::each(entries) { item =>
        if !first { out.push(','); }
        first = false;
        format(out, "{\"id\":", value::quoted(value::text(item, "id"))[..],
            ",\"cwd\":", value::quoted(cwd)[..],
            ",\"title\":", value::quoted(value::text(item, "summary"))[..],
            ",\"updatedAt\":", value::quoted(value::text(item, "updatedAt"))[..],
            ",\"status\":\"idle\",\"archived\":false,\"pinned\":false,");
        let prompt = value::text(item, "firstPrompt");
        format(out, "\"firstPrompt\":", value::quoted(prompt)[..],
            ",\"numMessages\":", value::number(item, "numMessages"), "}");
    }
    out.append("],\"nextCursor\":null}");
    return true;
}
