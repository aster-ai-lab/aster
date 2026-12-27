namespace guide;
import std;
import os;
import aster_core.store_files;
import aster_core.config_paths;
import .guide_data;

// Populate missing pages without removing local notes or replacing edits.
fn extract(home: const u8[:]) {
    let parent = config::join_path(home, "docs");
    let dir = config::join_path(parent, "user-guide");
    if !store::private_dir(home) || !store::private_dir(parent) || !store::private_dir(dir) { return; }
    for doc in DOCUMENTS {
        let file = config::join_path(dir, doc.name);
        if stat_kind(file, false) == 0 { store::publish_new(file, doc.content); }
    }
}
