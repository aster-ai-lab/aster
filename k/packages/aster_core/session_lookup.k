namespace inventory;
import std;
import .session_catalog;
import .turn;

thread_fn lookup(id: u8[], workspace: u8[], state: u8[], query: Query) {
    var out: u8[>..] = [];
    let ok = list(state, workspace, query, out);
    agent::post(agent::Event { kind: agent::CATALOG_RESULT, owner: if ok { 1 } else { 0 }, key: id[..], data: out[..], .. });
}
