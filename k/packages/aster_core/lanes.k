namespace lanes;
import std;
import channel;

const CONTROL = 0;
const QUERY = 1;
const EXECUTE = 2;
const GENERATE = 3;

const INTERNAL = 0;
const EXTERNAL = 1;
const HYBRID = 2;

struct Handler {
    mode: i64 = INTERNAL,
    timeout_ms: i64 = 60000,
}

struct Settings {
    lanes: Handler[4] = [Handler { .. }; 4],
}

fn for_tool(name: const u8[:]) -> i64 {
    if name == "read" || name == "ls" || name == "list_files" || name == "search" || name == "web_fetch" ||
       name == "web_search" || name == "code_symbols" || name == "code_navigation" ||
       name == "code_diagnostics" { return QUERY; }
    return EXECUTE;
}

fn label(lane: i64) -> const u8[:] {
    if lane == CONTROL { return "Control"; }
    if lane == QUERY { return "Query"; }
    if lane == EXECUTE { return "Execute"; }
    if lane == GENERATE { return "Generate"; }
    return "";
}

fn overrides_tools(settings: const Settings&) -> bool {
    return settings.lanes[QUERY].mode != INTERNAL || settings.lanes[EXECUTE].mode != INTERNAL;
}

struct Pending {
    owner: i64,
    epoch: i64,
    key: u8[],
    data: u8[],
    deadline: i64,
    reply: channel::ByteChannel,
}

fn clear(pending: Pending[>..]&, owner: i64) {
    var keep: Pending[>..] = [];
    for task in pending { if task.owner != owner { keep.push(copy(task)); } }
    if keep.len == pending.len { return; }
    pending.clear();
    for task in keep { pending.push(copy(task)); }
}
