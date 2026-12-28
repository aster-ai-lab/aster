namespace desktopdata;

import std;
import json;
import time;
import aster_core.session_catalog;
import aster_core.value;

fn epoch_ms(item: json::Node?, key: const u8[:]) -> i64 {
    let raw = value::text(item, key);
    var seconds = 0;
    if raw.len == 0 || !time::parse_rfc3339(raw, seconds) { return 0; }
    return seconds * 1000;
}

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
        let native = value::text(item, "id");
        let updated = epoch_ms(item, "updatedAt");
        format(out, "{\"id\":", value::quoted(str("aster:", native))[..],
            ",\"agentId\":\"aster\",\"nativeId\":", value::quoted(native)[..],
            ",\"title\":", value::quoted(value::text(item, "summary"))[..],
            ",\"preview\":", value::quoted(value::text(item, "firstPrompt"))[..],
            ",\"cwd\":", value::quoted(cwd)[..], ",\"createdAt\":null,\"updatedAt\":", updated,
            ",\"source\":\"aster\",\"origin\":null,\"status\":\"idle\",\"live\":false,\"resumable\":true,",
            "\"parent\":null,\"childCount\":0,\"model\":null,\"archived\":false,\"pinned\":false,\"internal\":false,\"unseenFailureId\":null,");
        let prompt = value::text(item, "firstPrompt");
        format(out, "\"firstPrompt\":", value::quoted(prompt)[..],
            ",\"numMessages\":", value::number(item, "numMessages"), "}");
    }
    out.append("],\"nextCursor\":null}");
    return true;
}
