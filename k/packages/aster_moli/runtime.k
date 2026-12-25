namespace moli;
import std;
import os;
import time;
import path;
import sync;
import aster_os;
import aster_web.fetch;
import aster_web.download;
import aster_core.config;
import aster_core.store;
import aster_json;
import .manifest;
import .locations;
import .cache;

struct Options {
    browser_path: const u8[:] = "",
    moli_cache_dir: const u8[:] = "",
    moli_version: const u8[:] = VERSION,
    moli_sha256: const u8[:] = "",
    auto_download_moli: bool = true,
}

fn explicit(options: Options, out: u8[>..]&) -> bool {
    if options.browser_path.len > 0 {
        if executable(options.browser_path) { out.append(options.browser_path); }
        return true;
    }
    var configured: u8[>..] = [];
    if !env("ASTER_MOLI_EXECUTABLE", configured) { return false; }
    out.append(named(configured)[..]);
    return true;
}

fn info(options: Options) -> u8[>..] {
    let platform = target();
    let root = cache_root(options.moli_cache_dir);
    let v = version(options.moli_version);
    let sidecar = packaged();
    var file: u8[>..] = [];
    let _ = explicit(options, file);
    if file.len == 0 { file.append(sidecar); }
    if file.len == 0 { file.append(system_install()[..]); }
    if file.len == 0 && root.len > 0 && platform.len > 0 && valid_version(v) {
        let dir = config::join_path(config::join_path(root, v), platform);
        let entry = config::join_path(dir, binary_name());
        if executable(entry) { file.append(entry); }
    }
    let target_json = if platform.len > 0 { value::quoted(platform) } else { str("null") };
    let executable_json = if file.len > 0 { value::quoted(file) } else { str("null") };
    let cache_json = if root.len > 0 { value::quoted(root) } else { str("null") };
    return str("{\"schema\":\"aster/moli-runtime-info/v1\",\"version\":", value::quoted(if v.len == 0 { VERSION } else { v })[..],
        ",\"target\":", target_json[..], ",\"executable\":", executable_json[..], ",\"packaged\":", sidecar.len > 0,
        ",\"cache_dir\":", cache_json[..], ",\"auto_download\":", options.auto_download_moli, "}");
}

fn release_url(v: const u8[:], platform: const u8[:]) -> u8[>..] {
    if !valid_version(v) || pinned(platform).len == 0 { return str(""); }
    var base: u8[>..] = [];
    if !env("ASTER_MOLI_RELEASE_BASE_URL", base) { format(base, REPOSITORY, "/releases/download/v", v); }
    while base.len > 0 && base[base.len-1] == '/' { base.pop(); }
    if !starts_with(base[..], "https://") || contains(base[..], '@') || contains(base[..], '?') || !web::public_url(base) { return str(""); }
    return str(base[..], "/moli-", platform, if ends_with(platform, "-msvc") { ".zip" } else { ".tar.gz" });
}

fn prepare(dir: const u8[:]) -> bool {
    if !make_dir_all(path::dir(dir)) || !store::private_dir(dir) { return false; }
    // Do not chmod an existing directory selected by the caller.
    return windows() || (stat_mode(dir, false) & 63) == 0;
}

fn ensure(options: Options, timeout_ms: i64, token: sync::CancelToken, out: u8[>..]&) -> bool {
    if out.len != 0 || sync::cancel_token_is_canceled(token) { return false; }
    let deadline = time::monotonic_ns() + clamp(timeout_ms, 1000, 3600000) * 1000000;
    if explicit(options, out) { return out.len > 0; }
    out.append(packaged()[..]);
    if out.len > 0 { return true; }
    let platform = target();
    if platform.len == 0 {
        out.append(system_install()[..]);
        return out.len > 0;
    }
    let v = version(options.moli_version);
    let expected = pin(v, platform, options.moli_sha256);
    let root = cache_root(options.moli_cache_dir);
    if expected.len != 64 || root.len == 0 { return false; }
    let version_dir = config::join_path(root, v);
    let dir = config::join_path(version_dir, platform);
    let file = config::join_path(dir, binary_name());
    if !prepare(root) || !prepare(version_dir) || !prepare(dir) { return false; }
    if cached(dir, v, platform, expected) { out.append(file); return true; }
    out.append(system_install()[..]);
    if out.len > 0 { return true; }
    if !options.auto_download_moli { return false; }
    let url = release_url(v, platform);
    if url.len == 0 { return false; }
    let lock = acquire(root, deadline, token);
    if lock == 0 { return false; }
    defer filelock::release(lock);
    if cached(dir, v, platform, expected) { out.append(file); return true; }
    let temp = config::join_path(dir, store::unique());
    defer delete_file(temp);
    var receipt = download::Receipt { .. };
    var diagnostic: u8[>..] = [];
    let request = download::Options { limit: MAX_ARCHIVE, connections: 1, deadline: deadline, token: token };
    var raw: u8[>..] = [];
    if !download::obtain(request, url, temp, receipt, diagnostic) || receipt.digest[..] != expected[..] ||
       !store::read_bounded(temp, MAX_ARCHIVE, raw) || time::monotonic_ns() >= deadline ||
       sync::cancel_token_is_canceled(token) || !publish(dir, v, platform, expected, raw) { return false; }
    out.append(file);
    return true;
}
