import aster_core;
import os;
import std;

fn test_content_budget_is_distinct_from_a_failed_read() {
    var before = effects::Snapshot { .. };
    var after = effects::Snapshot { bytes: 134217729, .. };
    effects::finish_capture(after, false);
    var changed = false;
    let delta = effects::delta(before, after, changed);
    assert(changed && find(delta, "\"incomplete\"") >= 0);
    assert(find(delta, "content") >= 0 && find(delta, "134217728") >= 0);
}

fn test_only_host_can_increase_observation_capacity() {
    var cat = config::Catalog { .. };
    let source = "workspace_observation_entries = 75000";
    assert(config::parse(source, cat, false));
    assert(cat.observation_entries == 50000);
    assert(config::parse(source, cat, true));
    assert(cat.observation_entries == 75000);
    assert(!config::parse("workspace_observation_entries=49999", cat, true));
    assert(!config::parse("workspace_observation_entries=200001", cat, true));
    assert(!config::parse("workspace_observation_entries=invalid", cat, true));
}

fn test_path_budget_is_distinct_from_entry_budget() {
    var root: u8[>..] = [];
    assert(os::create_temp_dir("aster-observation-", root));
    defer { os::remove_dir_all(root); }
    assert(write_file(config::join_path(root, "test.txt"), "data"));
    var before = effects::Snapshot { .. };
    var after = effects::Snapshot { .. };
    for _ in 8388608 { after.paths.push(120); }
    effects::scan(after, root, "");
    var changed = false;
    let delta = effects::delta(before, after, changed);
    assert(changed && after.partial && after.items.len == 0);
    assert(find(delta, "path bytes") >= 0 && find(delta, "8388608") >= 0);
}
