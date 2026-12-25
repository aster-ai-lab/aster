// Verify the actual upstream release without executing its contents.
import std;
import os;
import sync;
import aster_core;
import aster_moli;

fn main() {
    var root: u8[>..] = [];
    if !create_temp_dir("moli-release", root) { exit(1); }
    defer remove_dir_all(root);
    let platform = moli::target();
    let expected = moli::pinned(platform);
    if expected.len != 64 { exit(2); }
    let version_dir = config::join_path(root, moli::VERSION);
    let dir = config::join_path(version_dir, platform);
    if !moli::prepare(root) || !moli::prepare(version_dir) || !moli::prepare(dir) { exit(3); }
    var raw: u8[>..] = [];
    if !store::read_bounded(if moli::windows() { "release.zip" } else { "release.tar.gz" }, moli::MAX_ARCHIVE, raw) ||
       moli::digest(raw)[..] != expected { exit(4); }
    if !moli::publish(dir, moli::VERSION, platform, expected, raw) { exit(5); }
    let options = moli::Options { moli_cache_dir: root[..], auto_download_moli: false, .. };
    var file: u8[>..] = [];
    if !moli::ensure(options, 30000, sync::cancel_token_none(), file) ||
       file[..] != config::join_path(dir, moli::binary_name())[..] { exit(6); }
    var receipt: u8[>..] = [];
    if !read_file(config::join_path(dir, "receipt.json"), receipt) { exit(7); }
    print(receipt[..]);
}
