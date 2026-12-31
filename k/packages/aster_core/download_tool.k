namespace webtool;
import std;
import os;
import time;
import path;
import json;
import sync;
import aster_os;
import aster_web;
import .turn;
import .policy;
import .workspace;
import .permission_rules;
import .config;
import .store;
import .value;

fn integer(args: json::Node?, key: const u8[:], fallback: i64) -> i64 {
    return if json::member(args, key) { value::number(args, key, -1) } else { fallback };
}

fn download_options(args: json::Node?) -> bool {
    if !value::fields(args, " url file_path overwrite connections max_bytes timeout expected_sha256 ") ||
        !web::public_url(value::text(args, "url")) { return false; }
    let path = value::text(args, "file_path");
    if json::member(args, "file_path") && (trim(path).len == 0 || path.len > 3800 || path::is_abs(path) ||
        !config::clean(path) || ends_with(path, "/") || ends_with(path, "\\")) { return false; }
    let count = integer(args, "connections", 1);
    let cap = integer(args, "max_bytes", 536870912);
    let seconds = integer(args, "timeout", 300);
    let _, boolean = json::as_bool(json::member(args, "overwrite"));
    if count < 1 || count > 4 || cap < 1 || cap > download::MAX_SIZE || seconds < 1 || seconds > 3600 ||
        (json::member(args, "overwrite") && !boolean) { return false; }
    let hash = web::lower(value::text(args, "expected_sha256"));
    if json::member(args, "expected_sha256") && hash.len != 64 { return false; }
    for c in hash { if !ascii::is_digit(c) && (c < 'a' || c > 'f') { return false; } }
    return true;
}

fn remove_parts(directory: const u8[:], file: const u8[:], pin: u64) {
    if !filelock::matches_directory(pin, directory) { return; }
    for i in 4 { delete_file(str(file, ".", i)); }
    delete_file(file);
    delete_dir(directory);
}

fn allowed(run: const agent::Run&, destination: const u8[:]) -> bool {
    let record = str("{\"file_path\":", value::quoted(destination)[..], "}");
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let item, err = json::parse(record, nodes, buf);
    return err.len == 0 && !permissions::matches(run.denies, "write", true, run.workspace, item) &&
        !permissions::matches(run.denies, "download", true, run.workspace, item);
}

fn stamp(file: const u8[:], version: u64[6]&) -> bool {
    let info, ok = os::lstat(file);
    return ok && info.kind == 1 && filelock::node_stamp(file, info.size, info.mtime, version);
}

fn save_download(run: const agent::Run&, args: json::Node?, out: u8[>..]&, committed: u8[>..]&) -> bool {
    if !download_options(args) { out.append("Invalid public download URL, size, digest or relative file path"); return false; }
    let overwrite = value::flag(args, "overwrite");
    let path = value::text(args, "file_path");
    var full: u8[>..] = [];
    var version: u64[6] = [0; 6];
    var exists = false;
    if path.len > 0 {
        if !tools::resolve_for(run, path, false, full, true) || !allowed(run, full) { out.append("Download destination denied"); return false; }
        exists = stat_kind(full, false) != 0;
        if exists && (!overwrite || !stamp(full, version)) { out.append("Download destination exists or is unavailable"); return false; }
        full.clear();
        if !tools::resolve_for(run, path, true, full) { out.append("Download destination denied"); return false; }
    }
    let parent = if full.len > 0 { str(path::dir(full)) } else { str(run.workspace[..]) };
    let owner = filelock::pin_directory(parent);
    if owner == 0 { out.append("Download directory unavailable"); return false; }
    defer filelock::release(owner);
    let scratch = config::join_path(parent, str(".aster-download-", store::unique()[..]));
    if !os_detail::make_dir_exclusive(scratch) { out.append("Cannot stage download"); return false; }
    let pin = filelock::pin_directory(scratch);
    if pin == 0 { delete_dir(scratch); out.append("Cannot pin staging directory"); return false; }
    defer filelock::release(pin);
    let temporary = config::join_path(scratch, "payload");
    defer remove_parts(scratch, temporary, pin);
    if !chmod(scratch, 448) { out.append("Cannot restrict download directory"); return false; }
    let deadline = time::monotonic_ns() + integer(args, "timeout", 300) * 1000000000;
    let options = download::Options { limit: integer(args, "max_bytes", 536870912), connections: integer(args, "connections", 0),
        deadline: deadline, token: run.cancel };
    var receipt = download::Receipt { .. };
    if !download::obtain(options, value::text(args, "url"), temporary, receipt, out) {
        if out.len == 0 { out.append("Download failed"); }
        return false;
    }
    let expected = web::lower(value::text(args, "expected_sha256"));
    let verified = receipt.digest.len == 64 && (expected.len == 0 || receipt.digest[..] == expected[..]);
    let rel = if path.len > 0 { path } else { receipt.name[..] };
    if path.len == 0 {
        if !tools::resolve_for(run, rel, false, full) || !allowed(run, full) { out.append("Unsafe inferred file name"); return false; }
        exists = stat_kind(full, false) != 0;
        if exists && (!overwrite || !stamp(full, version)) { out.append("Download destination already exists"); return false; }
    }
    let lock = tools::change_lock(run);
    if lock == 0 { out.append("Workspace write lock unavailable"); return false; }
    defer filelock::release(lock);
    var target: u8[>..] = [];
    var current: u64[6] = [0; 6];
    let valid = filelock::matches_directory(owner, parent) && filelock::matches_directory(pin, scratch) &&
        tools::resolve_for(run, rel, false, target) && target[..] == full[..] && stat_kind(temporary, false) == 1 &&
        (if exists { stamp(target, current) && current[..] == version[..] } else { stat_kind(target, false) == 0 });
    if !policy::publish_download(receipt.size, options.limit, verified, valid, exists, overwrite,
        sync::cancel_token_is_canceled(run.cancel), time::monotonic_ns() >= deadline) {
        out.append(if !verified { "Downloaded SHA-256 mismatch. Nothing published." }
            else { "Download was cancelled, expired or its destination changed" });
        return false;
    }
    let saved = if exists { rename_file(temporary, target) } else { filelock::publish_once(temporary, target) };
    if !saved { out.append("Cannot publish download. Check the destination."); return false; }
    let relative = tools::display(run, full);
    format(committed, "sha256:", receipt.digest[..], relative);
    format(out, "{\"file_path\":", value::quoted(relative)[..], ",\"bytes\":", receipt.size, ",\"sha256\":\"", receipt.digest[..],
        "\",\"content_type\":", value::quoted(receipt.content_type)[..], ",\"connections\":", receipt.connections,
        ",\"range_supported\":", receipt.ranged, ",\"overwritten\":", exists,
        ",\"strategy\":\"", if receipt.connections > 1 { "parallel_range" } else { "sequential" }, "\"}");
    return true;
}
