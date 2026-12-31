import std;
import os;
import aster_core;
import aster_embedding;

fn test_partial_capture_cannot_reuse_durable_generation() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-index-", dir));
    defer os::remove_dir_all(dir);
    let workspace = config::join_path(dir, "目录 sample");
    let base = config::join_path(dir, "index");
    assert(make_dir(workspace));
    assert(write_file(config::join_path(workspace, "parcel.k"), "REDWOOD_PACKAGE 829"));
    var idx = retrieval::Index { .. };
    let model = embedding::Model { .. };
    retrieval::refresh(idx, workspace, model, base);
    assert(idx.durable && !idx.partial && idx.files == 1);
    let current = retrieval::pointer(base);
    assert(current.len > 0);
    var deep = str(workspace[..]);
    for _ in 49 {
        deep.append("/x");
        assert(make_dir(deep));
    }
    idx.valid_until = 0;
    retrieval::refresh(idx, workspace, model, base);
    assert(idx.partial && idx.files == 1);
    assert(!idx.durable && idx.generation.len == 0 && idx.valid_until > 0);
    assert(!retrieval::read_generation(idx, config::join_path(base, current)));
    assert(!retrieval::publish(idx, base));
    assert(retrieval::pointer(base)[..] == current[..]);
    assert(remove_dir_all(config::join_path(workspace, "x")));
    retrieval::refresh(idx, workspace, model, base);
    assert(idx.durable && !idx.partial && idx.files == 1);
    assert(retrieval::pointer(base)[..] == current[..]);
}

fn test_retrieval_catalog_eligibility() {
    assert(!policy::index_complete(false, -1));
    assert(!policy::index_complete(false, 0));
    assert(policy::index_complete(false, 1));
    assert(policy::index_complete(false, 100000));
    assert(!policy::index_complete(false, 100001));
    assert(!policy::index_complete(true, 1));
    assert(!policy::index_complete(true, 100000));
}

fn test_scan_reuses_only_owned_source_bytes() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-scan-", dir));
    defer os::remove_dir_all(dir);
    assert(write_file(config::join_path(dir, "01.md"), "first document"));
    assert(write_file(config::join_path(dir, "02.bin"), "bad\x00payload"));
    assert(write_file(config::join_path(dir, "03.txt"), ""));
    assert(write_file(config::join_path(dir, "04 中文.md"), "second"));
    assert(write_file(config::join_path(dir, ".env"), "excluded"));
    var idx = retrieval::Index { .. };
    let first = retrieval::capture(idx, dir);
    assert(idx.scanned == 4 && idx.files == 2 && idx.chunks.len == 2);
    assert(retrieval::content(idx, idx.chunks[0]) == "first document");
    assert(retrieval::content(idx, idx.chunks[1]) == "second");
    assert(retrieval::filename(idx, idx.chunks[1]) == "04 中文.md");
    assert(write_file(config::join_path(dir, "01.md"), "other document"));
    let second = retrieval::capture(idx, dir);
    assert(first[..] != second[..] && idx.files == 2 && !idx.partial);
    assert(retrieval::content(idx, idx.chunks[0]) == "other document");
    assert(retrieval::content(idx, idx.chunks[1]) == "second");
}

fn test_scan_excludes_extracted_toolchains_but_keeps_live_task_files() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-scan-toolchains-", dir));
    defer { os::remove_dir_all(dir); }
    let work = config::join_path(dir, ".work");
    let go = config::join_path(work, "go");
    let lake = config::join_path(dir, ".lake");
    assert(make_dir(work) && make_dir(go) && make_dir(lake));
    assert(write_file(config::join_path(go, "toolchain.lean"), "toolchain source"));
    assert(write_file(config::join_path(lake, "manifest.toml"), "toolchain metadata"));
    assert(write_file(config::join_path(dir, "task.k"), "active task source"));
    assert(write_file(config::join_path(work, "active.k"), "active staging task"));

    var idx = retrieval::Index { .. };
    retrieval::capture(idx, dir);
    assert(idx.files == 2 && idx.chunks.len == 2);
    assert(retrieval::filename(idx, idx.chunks[0]) == "task.k");
    assert(retrieval::filename(idx, idx.chunks[1]) == ".work/active.k");
}

fn test_text_budget_skips_current_entry_and_continues_directory_walk() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-scan-budget-", dir));
    defer os::remove_dir_all(dir);
    assert(write_file(config::join_path(dir, "00-large.txt"), "large entry"));
    assert(write_file(config::join_path(dir, "99-active.k"), "active entry"));

    var idx = retrieval::Index { .. };
    idx.texts.resize(67108864, 'x');
    assert(idx.texts.len == 67108864);
    idx.partial = true;
    var walker = retrieval::Scanner { .. };
    walker.dirs.push(retrieval::Directory { offset: 0, length: 0, depth: 0, parent: -1, .. });
    retrieval::scan(idx, dir, walker, 0);
    assert(idx.partial);
    assert(idx.scanned == 2);
    assert(idx.chunks.len == 0);
}
