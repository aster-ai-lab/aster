import std;
import os;
import aster_core;

// Offline interchange probe. Inputs are the fact file, session id,
// workspace root, policy version and an optional source sequence.
fn main() {
    var path: u8[>..] = [];
    var sid: u8[>..] = [];
    var root: u8[>..] = [];
    var version: u8[>..] = [];
    var upto: u8[>..] = [];
    arg(1, path);
    arg(2, sid);
    arg(3, root);
    arg(4, version);
    var sequence = 0;
    if arg_count() > 5 {
        arg(5, upto);
        let value, ok = parse_int(upto);
        if !ok || value < 0 { exit(2); }
        sequence = value;
    }
    let code, ok = parse_int(version);
    var raw: u8[>..] = [];
    if !ok || code < 0 || code > 4 || !store::read_bounded(path, store::MAX_HISTORY, raw) { exit(2); }
    var state = durable::Progress { .. };
    let policy = engineering::hash_value(code);
    let source = scope::prefix(sid, raw, sequence);
    if source.len == 0 { exit(3); }
    if !durable::replay(sid, root, policy, raw, state) { exit(4); }
    print("{\"source\":", source[..], ",\"definition\":", state.view[..], ",\"work_policy_digest\":", policy[..], "}");
}
