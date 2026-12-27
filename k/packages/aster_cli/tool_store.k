// Immutable local tool identities and installation paths. Listing reads
// current receipts. Project selections inspect versioned receipts directly.
namespace toolstore;
import std;
import os;
import path;
import json;
import crypto;
import text.unicode;
import aster_json;
import aster_os;
import aster_core.store_files;
import aster_core.config_paths;
import .env_command;
import .tool_version;
import .command_output;
import .tool_record;

const SCHEMA = "aster.use.tool-acquire.receipt.v1";
const ARCHIVE = "aster.use.tool-acquire.archive.v1";
const LIMIT = 4194304;

struct Receipt {
    name: u8[..255] = "",
    spec: u8[..4096] = "",
    version: u8[..255] = "",
    executable: u8[..255] = "",
    sha: u8[..64] = "",
    installed: i64 = 0,
}

root struct Layout {
    reason: u8[>..] = [],
    selector: u8[>..] = [],
    program: u8[>..] = [],
    bins: u8[>..] = [],
}

// The first declaration for a name is the public tool catalog entry.
fn catalog(name: const u8[:]) -> const u8[:] {
    if name == "uv" { return "github:astral-sh/uv"; }
    if name == "bun" { return "github:oven-sh/bun"; }
    if name == "node" { return "core:node"; }
    if name == "fd" { return "github:sharkdp/fd"; }
    if name == "rg" { return "github:BurntSushi/ripgrep"; }
    if name == "rtk" { return "github:rtk-ai/rtk"; }
    if name == "lark-cli" { return "github:larksuite/cli"; }
    if name == "gh" { return "github:cli/cli"; }
    if name == "ntn" { return "npm:ntn"; }
    if name == "babeldoc-stream" { return "pipx:babeldoc-stream"; }
    if name == "kbox" { return "github:aster-ai-lab/Box"; }
    if name == "aster-document" || name == "aster-office" { return "github:aster-ai-lab/aster"; }
    if name == "claude" { return "npm:@anthropic-ai/claude-code"; }
    if name == "codex" { return "npm:@openai/codex"; }
    if name == "opencode" { return "npm:opencode-ai"; }
    if name == "agy" { return "aqua:google-antigravity/antigravity-cli"; }
    if name == "openclaw" { return "npm:openclaw"; }
    if name == "dsh" { return "npm:@deepseek-ai/dsh"; }
    if name == "gemini" { return "npm:@google/gemini-cli"; }
    if name == "qwen" { return "npm:@qwen-code/qwen-code"; }
    if name == "kimi" { return "npm:@moonshot-ai/kimi-code"; }
    if name == "qoderclicn" { return "npm:@qodercn-ai/qoderclicn"; }
    if name == "copilot" { return "npm:@github/copilot"; }
    if name == "pi" { return "npm:@earendil-works/pi-coding-agent"; }
    if name == "hermes" { return "pipx:hermes-agent"; }
    if name == "mcode" { return "npm:@minimax-ai/code"; }
    return "";
}

fn valid_version(version: const u8[:]) -> bool {
    if version.len == 0 || version.len > 255 || find(version, "..") >= 0 { return false; }
    for c, i in version {
        if ascii::is_alnum(c) || c == '@' { continue; }
        if i == 0 || !contains("_.-+", c) { return false; }
    }
    return true;
}

fn digest(value: const u8[:]) -> bool {
    if value.len != 64 { return false; }
    for c in value {
        if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f') && !(c >= 'A' && c <= 'F') { return false; }
    }
    return true;
}

fn child(root: const u8[:], directory: const u8[:], name: const u8[:]) -> u8[>..] {
    return config::join_path(config::join_path(root, directory), name);
}

fn current(root: const u8[:], name: const u8[:], version: u8[>..]&) -> bool {
    if !envcommand::name_ok(name, true) { return false; }
    let file = child(root, "current", name);
    if stat_kind(file, false) == 0 { return true; }
    var raw: u8[>..] = [];
    if stat_kind(config::join_path(root, "current"), false) != 2 ||
        !store::read_bounded(file, 4096, raw) || !valid_version(trim(raw[..])) { return false; }
    version.append(trim(raw[..]));
    return true;
}

fn read_receipt(row: Receipt&, file: const u8[:], expected: const u8[:], version: const u8[:] = "") -> bool {
    var reason: u8[>..] = [];
    return checked_receipt(row, file, expected, version, reason);
}

fn checked_receipt(row: Receipt&, file: const u8[:], expected: const u8[:], version: const u8[:], reason: u8[>..]&) -> bool {
    var raw: u8[>..] = [];
    if !store::read_bounded(file, LIMIT, raw) { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, issue = json::parse(raw, nodes, strings);
    if issue.len > 0 || !toolrecord::fields(doc, raw, file,
        ["schema", "name", "spec", "version", "executable", "sha256", "installedAtMs"], reason) { return false; }
    let name = value::text(doc, "name");
    let id = value::text(doc, "version");
    let spec = value::text(doc, "spec");
    let exe = value::text(doc, "executable");
    let sha = value::text(doc, "sha256");
    let stamp = value::number(doc, "installedAtMs", -1);
    if value::text(doc, "schema") != SCHEMA || name != expected || (version.len > 0 && id != version) {
        format(reason, "receipt for ", expected, " does not match the current version");
        return false;
    }
    if !envcommand::name_ok(name, true) || name.len > row.name.cap || !valid_version(id) ||
       !envcommand::name_ok(exe, true) || exe.len > row.executable.cap ||
       spec.len > row.spec.cap || find(spec, ":") < 1 || !digest(sha) || stamp < 0 { return false; }
    row.name = name;
    row.version = id;
    row.executable = exe;
    row.spec = spec;
    row.sha = sha;
    row.installed = stamp;
    return true;
}

enum Record { Absent, Invalid, Found }

fn lookup(row: Receipt&, root: const u8[:], name: const u8[:], version: const u8[:], reason: u8[>..]&) -> Record {
    if !envcommand::name_ok(name, true) || !valid_version(version) { return .Invalid; }
    let receipts = config::join_path(root, "receipts");
    let folder = config::join_path(receipts, name);
    for dir in [receipts[..], folder[..]] {
        let kind = stat_kind(dir, false);
        if kind != 0 && kind != 2 { return .Invalid; }
    }
    let file = config::join_path(folder, str(version, ".json"));
    if stat_kind(file, false) != 0 {
        return if checked_receipt(row, file, name, version, reason) { .Found } else { .Invalid };
    }
    var pointer: u8[>..] = [];
    if !current(root, name, pointer) { return .Invalid; }
    if pointer[..] != version { return .Absent; }
    let prior = config::join_path(receipts, str(name, ".json"));
    return if checked_receipt(row, prior, name, version, reason) { .Found } else { .Invalid };
}

fn load(row: Receipt&, root: const u8[:], name: const u8[:], version: const u8[:]) -> bool {
    var reason: u8[>..] = [];
    return lookup(row, root, name, version, reason) == .Found;
}

fn list(root: const u8[:], machine: bool) -> i32 {
    let receipts = config::join_path(root, "receipts");
    var entries: dirscan::Entry[>..] = [];
    if stat_kind(receipts, false) != 0 &&
       (stat_kind(receipts, false) != 2 || !dirscan::read(receipts, entries)) { return cmdout::fail("read tool receipts"); }
    sort(entries[..]) { a, b => compare(a.name, b.name) < 0 }
    var out: u8[>..] = [];
    if machine { out.push('['); }
    var count = 0;
    for entry in entries {
        let base = entry.name[..];
        if starts_with(base, ".") || !ends_with(base, ".json") || ends_with(base, ".failure.json") { continue; }
        let name = base[..base.len-5];
        var row = Receipt { .. };
        var pointer: u8[>..] = [];
        if !read_receipt(row, config::join_path(receipts, base), name) || !current(root, name, pointer) ||
            pointer[..] != row.version[..] {
            return cmdout::fail(str("receipt for ", name, " does not match the current version"));
        }
        if machine {
            if count > 0 { out.push(','); }
            format(out, "\n  {\n    \"schema\": \"", SCHEMA, "\",\n    \"name\": ", value::quoted(row.name),
                ",\n    \"spec\": ", value::quoted(row.spec), ",\n    \"version\": ", value::quoted(row.version),
                ",\n    \"executable\": ", value::quoted(row.executable), ",\n    \"sha256\": ", value::quoted(row.sha),
                ",\n    \"installedAtMs\": ", row.installed, "\n  }");
        } else { format(out, row.name[..], "\t", row.version[..], "\t", row.executable[..], "\n"); }
        count++;
    }
    if machine { out.append(if count == 0 { "]\n" } else { "\n]\n" }); }
    else if count == 0 { format(out, "No tools installed under ", root, ".\n"); }
    return cmdout::write(out);
}

fn installation(root: const u8[:], row: const Receipt&) -> u8[>..] {
    return config::join_path(child(root, "installs", row.name), row.version);
}

fn receipt_path(root: const u8[:], row: const Receipt&, suffix: const u8[:]) -> u8[>..] {
    return config::join_path(child(root, "receipts", row.name), str(row.version[..], suffix));
}

// Archive entrypoints may be symlinks. Check the resolved member against
// the declared archive, then retain the original path for argv and PATH.
fn member(root: const u8[:], source: const u8[:], resolved: u8[>..]&) -> bool {
    if source.len == 0 || path::is_abs(source) || contains(source, 0) { return false; }
    for part in split(source, '/') {
        if part == ".." || part.len == 0 { return false; }
    }
    var target: u8[>..] = [];
    if !realpath(config::join_path(root, source), target) || !path::relative(root, target, resolved) { return false; }
    if resolved[..] == ".." || starts_with(resolved, "../") || starts_with(resolved, "..\\") || path::is_abs(resolved) { return false; }
    for i in resolved.len { if path::is_sep(resolved[i]) { resolved[i] = '/'; } }
    return true;
}

fn layout(root: const u8[:], row: const Receipt&, out: Layout&) -> bool {
    let folder = installation(root, row);
    let path = receipt_path(root, row, ".archive.json");
    if stat_kind(config::join_path(root, "installs"), false) != 2 ||
       stat_kind(child(root, "installs", row.name), false) != 2 || stat_kind(folder, false) != 2 { return false; }
    if stat_kind(path, false) == 0 {
        let file = config::join_path(folder, row.executable);
        if stat_kind(file, false) != 1 || !duplex::executable_file(file) { return false; }
        out.program.append(file[..]);
        out.bins.append(folder[..]);
        out.bins.push(0);
        return true;
    }
    var raw: u8[>..] = [];
    if !store::read_bounded(path, 16777216, raw) { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, issue = json::parse(raw, nodes, strings);
    let names = json::member(doc, "entrypoints");
    let directories = json::member(doc, "bin_dirs");
    let entries = json::member(doc, "entries");
    if issue.len > 0 || value::text(doc, "schema") != ARCHIVE || value::text(doc, "name") != row.name[..] ||
       value::text(doc, "version") != row.version[..] || value::text(doc, "spec") != row.spec[..] ||
       !digest(value::text(doc, "archive_sha256")) || !value::is_object(names) || !value::is_object(entries) ||
       !value::is_array(directories) { return false; }
    var base: u8[>..] = [];
    if !realpath(folder, base) { return false; }
    guard names else { return false; }
    json::each(names) { entry =>
        let relative, valid = json::as_string(entry);
        var resolved: u8[>..] = [];
        if !valid || !member(base, relative, resolved) { return false; }
        let info = json::member(entries, resolved);
        let file = config::join_path(folder, relative);
        if value::text(info, "kind") != "file" || !duplex::executable_file(file) { return false; }
        if entry.key == row.executable[..] {
            if value::text(info, "sha256") != row.sha[..] || out.program.len > 0 { return false; }
            out.program.append(file[..]);
        }
    }
    guard directories else { return false; }
    json::each(directories) { item =>
        let relative, valid = json::as_string(item);
        var resolved: u8[>..] = [];
        if !valid || !member(base, relative, resolved) { return false; }
        let dir = config::join_path(folder, relative);
        if !is_dir(dir) { return false; }
        out.bins.append(dir[..]);
        out.bins.push(0);
    }
    return out.program.len > 0 && out.bins.len > 0;
}

fn versions(root: const u8[:], name: const u8[:], rows: toolversion::Candidate[>..]&, reason: u8[>..]&, spec: const u8[:] = "") -> bool {
    if !envcommand::name_ok(name, true) { return false; }
    let parent = config::join_path(root, "installs");
    let folder = config::join_path(parent, name);
    if stat_kind(folder, false) == 0 { return true; }
    var entries: dirscan::Entry[>..] = [];
    if stat_kind(parent, false) != 2 || stat_kind(folder, false) != 2 ||
       !dirscan::read(folder, entries) || entries.len > 10000 { return false; }
    for entry in entries {
        let id = entry.name[..];
        if starts_with(id, ".") { continue; }
        if entry.kind != 2 || !valid_version(id) { return false; }
        var row = Receipt { .. };
        let record = lookup(row, root, name, id, reason);
        if record == .Invalid {
            if reason.len == 0 { format(reason, "invalid installation record for ", name, "@", id); }
            return false;
        }
        if record == .Absent { continue; }
        if spec.len > 0 && (row.spec[..] != spec || row.executable[..] != name) { continue; }
        rows.push(toolversion::Candidate { id: row.version, prerelease: toolversion::prerelease(id), .. });
    }
    return true;
}

fn resolve(root: const u8[:], name: const u8[:], request: const u8[:], row: Receipt&, disk: Layout&, implicit: bool = false, records_only: bool = false) -> bool {
    let spec = catalog(name);
    if spec.len == 0 { return false; }
    var rows: toolversion::Candidate[>..] = [];
    if !versions(root, name, rows, disk.reason, spec) {
        if disk.reason.len == 0 { format(disk.reason, "invalid tool installation: ", name); }
        return false;
    }
    var listing = Index { .. };
    if !cache(root, spec, listing) {
        disk.reason.append(if listing.reason.len == 0 { "invalid tool spec: version cache identity mismatch" } else { listing.reason[..] });
        return false;
    }
    if listing.found {
        for i in rows.len {
            for release in listing.releases {
                if release.id[..] == rows[i].id[..] { rows[i].prerelease = release.prerelease; break; }
            }
        }
    }
    if implicit { disk.selector.append("latest"); }
    else {
        if starts_with(request, "sub-") && ends_with(request, ":latest") && !listing.found { return false; }
        let choices = if listing.found { listing.releases[..] } else { rows[..] };
        if !toolversion::effective(choices, listing.aliases, request, disk.selector) { return false; }
    }
    let index = toolversion::select_version(rows, disk.selector);
    if index < 0 || !load(row, root, name, rows[index].id) || row.spec[..] != spec ||
       row.executable[..] != name { return false; }
    return records_only || layout(root, row, disk);
}

fn inventory(root: const u8[:], rows: Receipt[>..]&, reason: u8[>..]&, filter: const u8[:] = "") -> bool {
    let folder = config::join_path(root, "installs");
    if stat_kind(folder, false) == 0 { return true; }
    var names: dirscan::Entry[>..] = [];
    if stat_kind(folder, false) != 2 || !dirscan::read(folder, names) || names.len > 10000 { return false; }
    for entry in names {
        let name = entry.name[..];
        if starts_with(name, ".") { continue; }
        if filter.len > 0 {
            var wanted = false;
            for arg in split(filter, 0) { if name == arg { wanted = true; break; } }
            if !wanted { continue; }
        }
        if entry.kind != 2 || !envcommand::name_ok(name, true) { return false; }
        var ids: toolversion::Candidate[>..] = [];
        if !versions(root, name, ids, reason) || ids.len + rows.len > 10000 { return false; }
        for id in ids {
            var row = Receipt { .. };
            if !load(row, root, name, id.id) { return false; }
            rows.push(row);
        }
    }
    sort(rows[..]) { a, b =>
        let by_name = compare(a.name, b.name);
        by_name < 0 || (by_name == 0 && toolversion::order(a.version, b.version) < 0)
    }
    return true;
}

root struct Index {
    reason: u8[>..] = [],
    releases: toolversion::Candidate[>..] = [],
    aliases: toolversion::Alias[>..] = [],
    listing: u8[>..] = [],
    found: bool = false,
}

// Provider labels (including Node lts/*) are selectors, never filenames.
fn label(name: const u8[:]) -> bool {
    return name.len <= 255 && !contains(name, ':') && envcommand::version(name, 0);
}

fn sort_listing(index: Index&) -> bool {
    sort(index.releases[..]) { a, b => toolversion::order(a.id, b.id) < 0 }
    for i in 1..index.releases.len {
        if index.releases[i-1].id[..] == index.releases[i].id[..] { return false; }
    }
    sort(index.aliases[..]) { a, b => compare(a.key, b.key) < 0 }
    for i in 1..index.aliases.len {
        if index.aliases[i-1].key[..] == index.aliases[i].key[..] { return false; }
    }
    return true;
}

fn cache_file(root: const u8[:], spec: const u8[:]) -> u8[>..] {
    var sha: u8[>..] = [];
    crypto::sha256_hex(spec, sha);
    let folder = config::join_path(root, "cache/versions");
    return config::join_path(folder, str(sha[..], ".json"));
}

fn cache(root: const u8[:], spec: const u8[:], index: Index&, render: bool = false) -> bool {
    let file = cache_file(root, spec);
    let folder = path::dir(file);
    if stat_kind(file, false) == 0 { return true; }
    if stat_kind(folder, false) != 2 || stat_kind(config::join_path(root, "cache"), false) != 2 { return false; }
    var raw: u8[>..] = [];
    if !store::read_bounded(file, 8388608, raw) { return false; }
    var nodes: json::Node[>..] = [];
    var pool: u8[>..] = [];
    let doc, issue = json::parse(raw, nodes, pool);
    let data = json::member(doc, "listing");
    let items = json::member(data, "versions");
    let labels = json::member(data, "aliases");
    if issue.len > 0 || !toolrecord::fields(doc, raw, file, ["schema", "spec", "listing"], index.reason) ||
        !toolrecord::fields(data, raw, file, ["versions", "aliases"], index.reason) ||
       value::text(doc, "schema") != "aster.use.tool-acquire.versions.v1" ||
       value::text(doc, "spec") != spec || !value::is_array(items) || !value::is_object(labels) { return false; }
    guard items else { return false; }
    json::each(items) { item =>
        let id = value::text(item, "version");
        let pre, valid = json::as_bool(json::member(item, "prerelease"));
        if !valid || !label(id) || index.releases.len >= 10000 ||
           !toolrecord::fields(item, raw, file, ["version", "prerelease"], index.reason) { return false; }
        var next = toolversion::Candidate { prerelease: pre, .. };
        next.id = id;
        index.releases.push(next);
    }
    guard labels else { return false; }
    json::each(labels) { label =>
        let target, valid = json::as_string(label);
        var next = toolversion::Alias { .. };
        if !valid || !toolstore::label(label.key) || target.len > next.target.cap ||
           !envcommand::version(target, 0) || index.aliases.len >= 10000 { return false; }
        next.key = label.key;
        next.target = target;
        index.aliases.push(next);
    }
    if !sort_listing(index) { return false; }
    index.found = true;
    return !render || cmdout::pretty(index.listing, data);
}

fn remote(root: const u8[:], name: const u8[:], machine: bool) -> i32 {
    let spec = catalog(name);
    if spec.len == 0 { return cmdout::fail(str("unknown tool: ", name)); }
    var index = Index { .. };
    if !cache(root, spec, index, machine) {
        return cmdout::fail(if index.reason.len == 0 { "invalid tool spec: version cache identity mismatch" } else { index.reason[..] });
    }
    if !index.found {
        return cmdout::fail(str("cached version metadata missing for ", spec,
            "; refresh with \x60aster tool ls-remote\x60 while online"));
    }
    if machine { index.listing.push('\n'); return cmdout::write(index.listing); }
    var out: u8[>..] = [];
    for row in index.releases { format(out, row.id[..], "\n"); }
    return cmdout::write(out);
}
