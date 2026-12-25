import std;
import os;
import aster_core;
import aster_vec;
import aster_os;

fn test_memory_pin_checks_bytes_and_identity() {
    var host: u8[>..] = [];
    assert(host_os(host));
    if host[..] == "windows" { return; }
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-memory-pin-", dir));
    defer os::remove_dir_all(dir);
    let path = config::join_path(dir, "snapshot");
    var data: u8[>..] = [];
    data.resize(66000, 'a');
    assert(write_file(path, data));
    let pin = filelock::pin_source(path);
    assert(pin != 0);
    defer filelock::close_source(pin);
    assert(filelock::source_matches(pin, path, data));
    data[32999] = 'z';
    assert(!filelock::source_matches(pin, path, data));
    assert(write_file(path, data));
    assert(filelock::source_matches(pin, path, data));
    assert(!filelock::source_matches(pin, path, data[..65999]));
    assert(write_file(path, data[..65536]));
    assert(!filelock::source_matches(pin, path, data));
    assert(filelock::source_matches(pin, path, data[..65536]));
    assert(write_file_atomic(path, data[..65536]));
    assert(!filelock::source_matches(pin, path, data[..65536]));
    assert(filelock::pin_source(dir) == 0);
}

fn test_memory_view_closes_pins_on_invalidation() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-view-pin-", dir));
    defer os::remove_dir_all(dir);
    assert(make_dir(config::join_path(dir, "segments")));
    assert(make_dir(config::join_path(dir, "wal")));
    var view = memory::View { observing: true, keep_files: true, .. };
    var c = avec::Collection { .. };
    defer memory::invalidate(view, c);
    view.root.append(dir[..]);
    for i in 11 {
        let file = config::join_path(dir, str(i));
        assert(write_file(file, "abc"));
        memory::remember(view, file, "abc");
    }
    assert(memory::unchanged(view, dir));
    assert(view.pins.len <= 8);
    assert(write_file(config::join_path(dir, "9"), "new"));
    assert(!memory::unchanged(view, dir));
    memory::invalidate(view, c);
    assert(view.pins.len == 0 && view.keep_files);
}
