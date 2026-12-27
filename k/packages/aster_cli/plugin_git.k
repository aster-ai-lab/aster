// Remote snapshots use Git objects and a bounded archive. No checkout,
// submodule, package manager or code from the plugin runs at install time.
namespace plugingit;
import std;
import os;
import path;
import uuid;
import sync;
import archive.tar;
import json;
import toml;
import text.unicode;
import aster_json;
import aster_core.process;
import aster_core.lsp;
import aster_core.config_paths;
import aster_core.store_files;
import .plugin_registry;
import .plugin_config;
import .command_output;

root struct Source {
    url: u8[>..] = [],
    reference: u8[>..] = [],
    subdir: u8[>..] = [],
}

fn valid_ref(label: const u8[:]) -> bool {
    if label.len == 0 || label.len > 512 || label[0] == '-' || label[0] == '.' || label[0] == '/' ||
       ends_with(label, ".") || ends_with(label, "/") || ends_with(label, ".lock") ||
       find(label, "..") >= 0 || find(label, "//") >= 0 || find(label, "/.") >= 0 { return false; }
    for c in label { if !ascii::is_alnum(c) && !contains("-_./+", c) { return false; } }
    return true;
}

fn pinned(label: const u8[:]) -> bool {
    if label.len != 40 { return false; }
    for c in label { if !contains("0123456789abcdefABCDEF", c) { return false; } }
    return true;
}

fn valid_segment(text: const u8[:]) -> bool {
    if text.len == 0 || text[0] == '-' || text == "." || text == ".." { return false; }
    for c in text { if !ascii::is_alnum(c) && !contains("-_.", c) { return false; } }
    return true;
}

fn parse(raw: const u8[:], src: Source&) -> bool {
    if raw.len == 0 || raw.len > 4096 { return false; }
    let input, subdir, has_part = split_once(raw, '#');
    if has_part && (subdir.len == 0 || !plugincmd::safe_subdir(subdir)) { return false; }
    let scp = starts_with(input, "git@");
    let https = starts_with(input, "https://");
    let ssh = starts_with(input, "ssh://git@");
    let offset = if scp { 4 } else if https { 8 } else if ssh { 10 } else { 0 };
    let location, reference, has_ref = split_once(input[offset..], '@');
    if has_ref && !valid_ref(reference) { return false; }
    let owner, repo, separated = split_once(location, if scp { ':' } else { '/' });
    if !separated || !valid_segment(owner) || !valid_segment(path::base(repo)) { return false; }
    for part in split(repo, '/') { if !valid_segment(part) { return false; } }
    if scp || https || ssh {
        src.url.append(input[..offset+location.len]);
    } else {
        if contains(repo, '/') { return false; }
        format(src.url, "https://github.com/", location, if ends_with(location, ".git") { "" } else { ".git" });
    }
    src.reference.append(reference);
    src.subdir.append(subdir);
    return true;
}

fn require_sha(home: const u8[:]) -> bool {
    var flag: u8[>..] = [];
    if env("GROK_MARKETPLACE_REQUIRE_SHA", flag) {
        to_lower(flag[..]);
        if flag[..] == "1" || flag[..] == "true" || flag[..] == "yes" || flag[..] == "on" { return true; }
    }
    for root in [home, "/etc/aster", "/etc/grok"] {
        for name in ["requirements.toml", "managed_config.toml", "config.toml"] {
            if root != home && name == "config.toml" { continue; }
            let file = config::join_path(root, name);
            if stat_kind(file, false) == 0 { continue; }
            var raw: u8[>..] = [];
            var doc = toml::Doc { .. };
            if !store::read_bounded(file, pluginprefs::LIMIT, raw) || pluginprefs::parse(raw, doc) < 0 { return true; }
            let enabled, valid = toml::get_bool(doc, "marketplace.require_sha");
            if enabled || (!valid && toml::has(doc, "marketplace.require_sha")) { return true; }
        }
    }
    return false;
}

fn git(folder: const u8[:], args: const u8[:], out: u8[>..]&, limit: i64 = 4194304) -> bool {
    var app: u8[>..] = [];
    if !intelligence::executable(folder, "git", app) { return false; }
    let argv = str(app[..], "\0--no-pager\0-c\0protocol.allow=never\0-c\0protocol.https.allow=always\0",
        "-c\0protocol.ssh.allow=always\0-c\0submodule.recurse=false\0-c\0core.hooksPath=/dev/null\0",
        args, "\0\0");
    var err: u8[>..] = [];
    return process::run(argv, folder, "\n", 90000, limit, sync::cancel_token_none(), out, err, -1, "",
        "GIT_TERMINAL_PROMPT=0\0GIT_OPTIONAL_LOCKS=0\0") == 0;
}

fn probe(url: const u8[:]) -> bool {
    var home: u8[>..] = [];
    var out: u8[>..] = [];
    return cwd(home) && git(home, str("ls-remote\0--exit-code\0--\0", url, "\0HEAD"), out) && trim(out).len > 0;
}

fn unpack(raw: const u8[:], folder: const u8[:]) -> bool {
    var archive = tar::Archive { .. };
    if !tar::parse(raw, archive) || archive.entries.len == 0 || archive.entries.len > 50000 || !make_dir(folder) { return false; }
    for entry, i in archive.entries {
        let name = tar::entry_name(archive, i);
        let dir = entry.typeflag == tar::TYPE_DIR;
        if entry.typeflag == 'g' || entry.typeflag == '2' { continue; }
        if !dir && entry.typeflag != tar::TYPE_FILE { return false; }
        let relative = if dir && ends_with(name, "/") { name[..name.len-1] } else { name };
        if relative.len == 0 || !unicode::valid_utf8(relative) || !plugincmd::safe_subdir(relative) { return false; }
        for part in split(relative, '/') {
            var lower = str(part);
            to_lower(lower[..]);
            if lower[..] == ".git" || ends_with(part, " ") || ends_with(part, ".") { return false; }
        }
        let path = config::join_path(folder, relative);
        if dir {
            if !os::make_dir_all(path) { return false; }
        } else {
            if !os::make_dir_all(path::dir(path)) || stat_kind(path, false) != 0 ||
               !write_file(path, tar::entry_data(raw, archive, i)) || !chmod(path, entry.mode & 511) { return false; }
        }
    }
    return true;
}

fn fetch(src: const Source&, folder: const u8[:], commit: u8[>..]&) -> bool {
    var id: u8[>..] = [];
    uuid::format(uuid::v4(), id);
    let db = config::join_path(path::dir(folder), str(".objects-", id[..]));
    if !make_dir(db) { return false; }
    defer os::remove_dir_all(db);
    var out: u8[>..] = [];
    if !git(db, "init\0--bare\0--quiet\0--template=\0.", out) { return false; }
    let revision = if src.reference.len == 0 { "HEAD" } else { src.reference[..] };
    out.clear();
    if !git(db, str("fetch\0--no-tags\0--no-recurse-submodules\0--depth=1\0--\0", src.url[..], "\0", revision), out) { return false; }
    out.clear();
    if !git(db, "rev-parse\0--verify\0FETCH_HEAD^{commit}", out) || !pinned(trim(out)) { return false; }
    commit.append(trim(out));
    to_lower(commit[..]);
    if pinned(revision) {
        var expected = str(revision);
        to_lower(expected[..]);
        if commit[..] != expected[..] { return false; }
    }
    var archive: u8[>..] = [];
    return git(db, str("archive\0--format=tar\0", commit[..]), archive, 67108864) && unpack(archive, folder);
}

fn tag(path: const u8[:], push: bool, force: bool, dry_run: bool) -> i32 {
    var root: u8[>..] = [];
    if !realpath(path, root) || stat_kind(root, false) != 2 { return cmdout::fail("Plugin directory not found"); }
    var raw: u8[>..] = [];
    for part in ["plugin.json", ".grok-plugin/plugin.json", ".claude-plugin/plugin.json"] {
        let file = config::join_path(root, part);
        if stat_kind(file, false) == 0 { continue; }
        var resolved: u8[>..] = [];
        if !realpath(file, resolved) || file[..] != resolved[..] || !store::read_bounded(file, 4194304, raw) {
            return cmdout::fail("Cannot read plugin manifest");
        }
        break;
    }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, error = json::parse(raw, nodes, strings);
    let version = value::text(doc, "version");
    let number = if starts_with(version, "v") || starts_with(version, "V") { version[1..] } else { version };
    if error.len > 0 || !plugincmd::valid_name(value::text(doc, "name")) || !valid_ref(number) || contains(number, '/') {
        return cmdout::fail("A valid plugin.json name and version are required to create a release tag");
    }
    let label = str("v", number);
    var out: u8[>..] = [];
    if !git(root, "status\0--porcelain", out) { return cmdout::fail("Cannot read plugin repository status"); }
    if !force && out.len > 0 { return cmdout::fail("Working tree is dirty. Commit changes first, or use --force."); }
    if dry_run {
        print("Would create tag: ", label[..]);
        if push { print("Would push tag to remote."); }
        return 0;
    }
    out.clear();
    if !git(root, str("tag\0", if force { "--force\0" } else { "" }, "--\0", label[..]), out) {
        return cmdout::fail("Failed to create tag");
    }
    print("Created tag: ", label[..]);
    if push {
        out.clear();
        if !git(root, str("push\0", if force { "--force\0" } else { "" }, "--no-follow-tags\0origin\0refs/tags/", label[..]), out) {
            return cmdout::fail("Failed to push tag");
        }
        print("Pushed tag ", label[..], " to origin.");
    }
    return 0;
}
