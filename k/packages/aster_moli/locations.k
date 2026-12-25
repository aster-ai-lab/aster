namespace moli;
import std;
import os;
import path;
import aster_core.config;
import aster_os;
import .manifest;

fn windows() -> bool {
    var name: u8[>..] = [];
    return host_os(name) && name[..] == "windows";
}

fn binary_name() -> const u8[:] {
    return if windows() { "moli.exe" } else { "moli" };
}

fn executable(file: const u8[:]) -> bool {
    if file.len == 0 || contains(file, 0) || stat_kind(file, true) != 1 { return false; }
    let mode = stat_mode(file, true);
    return windows() || (mode >= 0 && (mode & 73) != 0);
}

fn named(name: const u8[:]) -> u8[>..] {
    if name.len == 0 || contains(name, 0) { return str(""); }
    if path::is_abs(name) || contains(name, '/') || contains(name, '\\') {
        return if executable(name) { str(name) } else { str("") };
    }
    var dirs: u8[>..] = [];
    if env("PATH", dirs) {
        for dir in split(dirs[..], if windows() { ';' } else { ':' }) {
            if !path::is_abs(dir) { continue; }
            let file = config::join_path(dir, name);
            if executable(file) { return str(file[..]); }
        }
    }
    return str("");
}

fn layout(file: const u8[:]) -> u8[>..] {
    if file.len == 0 { return str(""); }
    let parent = path::dir(file);
    let above = path::dir(parent);
    let resources = config::join_path(above, "Resources");
    for root in [parent, above, resources[..]] {
        if root.len == 0 { continue; }
        for sub in ["", "moli", "resources", "resources/moli"] {
            let candidate = config::join_path(config::join_path(root, sub), binary_name());
            if executable(candidate) { return str(candidate[..]); }
        }
    }
    return str("");
}

fn packaged() -> u8[>..] {
    var file: u8[>..] = [];
    if env("ASTER_MOLI_PATH", file) && executable(file) { return str(file[..]); }
    var dir: u8[>..] = [];
    if env("ASTER_MOLI_DIR", dir) {
        let target_file = config::join_path(dir, binary_name());
        if executable(target_file) { return str(target_file[..]); }
    }
    var image: u8[>..] = [];
    let cli = named(if windows() { "aster.exe" } else { "aster" });
    let _ = product::executable(image);
    for candidate in [image[..], cli[..]] {
        if candidate.len == 0 { continue; }
        let local = layout(candidate);
        if local.len > 0 { return str(local[..]); }
        var canonical: u8[>..] = [];
        if realpath(candidate, canonical) && canonical[..] != candidate {
            let resolved = layout(canonical);
            if resolved.len > 0 { return str(resolved[..]); }
        }
    }
    return str("");
}

fn system_install() -> u8[>..] {
    for key in ["ASTER_SEARCH_MOLI_EXECUTABLE", "MOLI_EXECUTABLE", "MOLI"] {
        var value: u8[>..] = [];
        if env(key, value) {
            let candidate = named(value);
            if candidate.len > 0 { return str(candidate[..]); }
        }
    }
    let from_path = named(binary_name());
    if from_path.len > 0 { return str(from_path[..]); }
    var install: u8[>..] = [];
    var home: u8[>..] = [];
    let _ = env("MOLI_INSTALL_DIR", install);
    let _ = env(if windows() { "USERPROFILE" } else { "HOME" }, home);
    if path::is_abs(install) {
        let direct = config::join_path(install, binary_name());
        if executable(direct) { return str(direct[..]); }
    }
    if path::is_abs(home) {
        for sub in [".local/bin", ".cargo/bin", ".aster/bin"] {
            let candidate = config::join_path(config::join_path(home, sub), binary_name());
            if executable(candidate) { return str(candidate[..]); }
        }
    }
    if !windows() {
        for file in ["/opt/homebrew/bin/moli", "/usr/local/bin/moli", "/usr/bin/moli"] {
            if executable(file) { return str(file); }
        }
    }
    return str("");
}

fn cache_root(configured: const u8[:]) -> u8[>..] {
    var root: u8[>..] = [];
    if configured.len > 0 { root.append(configured); }
    else if !env("ASTER_MOLI_CACHE_DIR", root) {
        var base: u8[>..] = [];
        var system: u8[>..] = [];
        if !host_os(system) { return str(""); }
        if windows() { let _ = env("LOCALAPPDATA", base); }
        else if system[..] == "darwin" || !env("XDG_CACHE_HOME", base) || !path::is_abs(base) {
            var home: u8[>..] = [];
            if env("HOME", home) {
                base.clear();
                base.append(config::join_path(home, if system[..] == "darwin" { "Library/Caches" } else { ".cache" })[..]);
            }
        }
        if base.len == 0 && !temp_dir(base) { return str(""); }
        root.append(config::join_path(base, "aster/moli")[..]);
    }
    if !path::is_abs(root) || contains(root, 0) || path::dir(root) == root[..] { return str(""); }
    return root;
}
