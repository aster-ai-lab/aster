// Offline storage adapter used only for isolated interchange fixtures.
import std;
import os;
import aster_vec;
import aster_core;
import aster_os;

fn main() {
    var dir: u8[>..] = [];
    arg(1, dir);
    if dir.len == 0 || !is_dir(dir) { exit(1); }
    let root = config::join_path(dir, "durable_memory");
    let lock = memory::acquire(dir, root);
    if lock == 0 { exit(2); }
    defer filelock::release(lock);
    var c = avec::Collection { .. };
    if !memory::read_collection(root, c) { exit(3); }
    if arg_count() > 2 {
        var op: u8[>..] = [];
        arg(2, op);
        if op[..] == "checkpoint" {
            if !memory::publish(root, c) { exit(4); }
        } else if op[..] == "import" {
            if !memory::import_items(dir, root, c) { exit(5); }
        } else if op[..] == "inspect" {
            for item in c.docs { if item.active { print(memory::inspect(root, c, item)[..], "\n"); } }
            return;
        } else { exit(6); }
    }
    print(c.docs.len, " ", c.revision, " ", c.generation, " ", c.sequence);
}
