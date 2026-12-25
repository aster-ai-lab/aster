import std;
import os;
import json;
import aster_core;
import aster_os;

fn test_registry_duration_overflow_and_host_partition() {
    for bad in ["", "10", "d", "7x", "2.5s", "1H", "-1d", "9223372036854775808s", "106751991167301d"] {
        assert(worktree_gc::duration(bad) == -1);
    }
    assert(worktree_gc::duration(" 7d ") == 604800);
    assert(worktree_gc::duration("0s") == 0);
    assert(worktree_gc::duration("1h") == 3600);
    assert(worktree_gc::duration("30m") == 1800);
    assert(worktree_gc::duration("9223372036854775807s") == 9223372036854775807);
    assert(registry::hostname_tag(" __HELLO.Host_  ")[..] == "hello-host");
    assert(registry::hostname_tag("ß中文/@")[..].len == 0);
    assert(registry::hostname_tag("abcdefghijklmnopqrstuvwxyz")[..] == "abcdefghijklmnopqrstuvwx");
}

fn test_registry_force_only_relaxes_holds_and_never_removes_on_dry_run() {
    for mask in 128 {
        let expired = (mask & 1) != 0;
        let held = (mask & 2) != 0;
        let force = (mask & 4) != 0;
        let mounted = (mask & 8) != 0;
        let safe = (mask & 16) != 0;
        let current = (mask & 32) != 0;
        let dry = (mask & 64) != 0;
        let blocked = !expired || (held && !force) || mounted || !safe || !current || dry;
        assert(policy::reclaimable(expired, held, force, mounted, safe, current, dry) == !blocked);
    }
    assert(worktree_gc::matches("/path", "/path/inner\0", true));
    assert(!worktree_gc::matches("/path", "/path2/inner\0", true));
    assert(!worktree_gc::matches("/path", "/path/inner\0", false));
}

fn test_directory_names_are_not_line_delimited() {
    var root: u8[>..] = [];
    assert(os::create_temp_dir("aster-dir-", root));
    defer delete_dir(root);
    var host: u8[>..] = [];
    assert(host_os(host));
    let name = if host[..] == "windows" { "a松.txt" } else { "line one\nline two\n..\n松" };
    let file = config::join_path(root, name);
    assert(write_file(file, "retained"));
    defer delete_file(file);
    var names: dirscan::Entry[>..] = [];
    assert(dirscan::read(root, names) && names.len == 1);
    assert(names[0].name[..] == name && names[0].kind == 1);
}

fn test_recovery_ref_cannot_contain_other_commands_or_targets() {
    let id = "1234567890123456789012345678901234567890";
    let name = str(reclaimed::PREFIX, "a_B-1/2147483647/", id);
    assert(reclaimed::timestamp(name, id) == 2147483647);
    assert(reclaimed::component("/trees/--a_B-1.*/")[..] == "a_B-1");
    assert(reclaimed::component("/trees/松树.")[..] == "worktree");
    assert(reclaimed::timestamp(name, "a234567890123456789012345678901234567890") < 0);
    assert(!reclaimed::oid("0000000000000000000000000000000000000000"));
    for invalid in ["bad\ncreate ref", "..", "bad name", "mal/formed", "", "a\0b"] {
        assert(reclaimed::timestamp(str(reclaimed::PREFIX, invalid, "/100/", id), id) < 0);
    }
    for bad in ["", "-1", "1.5", "1111111111111111111111111", "\r"] {
        assert(reclaimed::timestamp(str(reclaimed::PREFIX, "tree/", bad, "/", id), id) < 0);
    }
}

fn test_copy_becoming_unique_is_not_reclaimable() {
    var root: u8[>..] = [];
    assert(os::create_temp_dir("aster-tree-", root));
    defer retirement::erase(root);
    let src = config::join_path(root, "source");
    let copy = config::join_path(root, "copy");
    let keep = config::join_path(copy, "registered");
    let original = config::join_path(src, "registered");
    assert(os::make_dir_all(src) && os::make_dir_all(copy));
    assert(write_file(keep, "a") && write_file(original, "a"));
    assert(reclaimed::duplicated(copy, src, "/\0"));
    assert(!reclaimed::duplicated(copy, src, str(copy[..], "/live\0")));
    assert(!reclaimed::duplicated(copy, keep, "/\0"));
    assert(write_file(original, "b"));
    assert(!reclaimed::duplicated(copy, src, "/\0"));
    assert(delete_file(original));
    assert(!reclaimed::duplicated(copy, src, "/\0"));
    let handle = filelock::pin_directory(copy);
    assert(handle != 0);
    defer filelock::release(handle);
    assert(!worktree_gc::discard_copy(handle, copy, src, "/\0"));
    var contents: u8[>..] = [];
    assert(store::read_bounded(keep, 1, contents) && contents[..] == "a");
}
