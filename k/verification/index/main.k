// Offline interchange adapter. Inputs must be isolated synthetic workspaces.
import std;
import os;
import aster_core;

fn main() {
    var root: u8[>..] = [];
    arg(1, root);
    if root.len == 0 || !is_dir(root) { exit(1); }
    var idx = retrieval::Index { .. };
    let hash = retrieval::capture(idx, root);
    let state = config::join_path(root, ".aster");
    let index = config::join_path(state, "index");
    if !store::private_dir(state) { exit(1); }
    let old = retrieval::pointer(index);
    if arg_count() > 2 {
        if old.len == 0 || !retrieval::read_generation(idx, config::join_path(index, old)) { exit(3); }
    } else if !retrieval::publish(idx, index) { exit(2); }
    print(idx.files, " ", idx.chunks.len, " ", hash[..], " ", retrieval::pointer(index)[..]);
}
