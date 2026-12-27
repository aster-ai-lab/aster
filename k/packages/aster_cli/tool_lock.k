// Project locks bind a declaration to an exact installation. A locked run
// never resolves its selector against a newer provider index.
namespace toollock;
import std;
import os;
import path;
import text.unicode;
import aster_json;
import aster_core.acl;
import aster_core.store_files;
import aster_core.config_paths;
import .command_output;
import .env_command;
import .tool_version;
import .tool_store;
import .tool_integrity;

const MAX_FILE = 1048576;
const MISSING = "project tool lock missing; run \x60aster tool lock\x60";
const DRIFT = "env lock does not match tool declarations; run \x60aster tool lock\x60 to update it";

struct Block {
    name: u8[..255] = "",
    start: i64 = 0,
    sequence: i64 = 0,
}

struct Fields {
    executable: u8[..255] = "",
    spec: u8[..4096] = "",
    request: u8[..1024] = "",
    selector: u8[..1024] = "",
    version: u8[..255] = "",
}

fn platform(identity: const u8[:]) -> u8[>..] {
    var host: u8[>..] = [];
    var arch: u8[>..] = [];
    if !host_os(host) || !host_arch(arch) { return str(""); }
    let cpu = if arch[..] == "arm64" { "aarch64" } else if arch[..] == "amd64" { "x86_64" } else { arch[..] };
    if host[..] == "darwin" { return str(cpu, "-macos-"); }
    if host[..] == "linux" { return str(cpu, "-linux-", if ends_with(identity, "-musl") { "musl" } else { "gnu" }); }
    if host[..] == "windows" { return str(cpu, "-windows-msvc"); }
    return str("");
}

fn fail(message: const u8[:]) -> bool {
    cmdout::fail(message);
    return false;
}

fn invalid(message: const u8[:]) -> bool { return fail(str("invalid env lock: ", message)); }

fn mismatch(name: const u8[:]) -> bool {
    return fail(str("installed or downloaded files do not match env lock for ", name));
}

fn text(input: acl::Scanner&, out: u8[>..]&) -> bool {
    let token = acl::next(input);
    return token.tag == 's' && envcommand::string(token, out) && !contains(out, 0);
}

fn index(input: acl::Scanner&, identity: const u8[:], blocks: Block[>..]&, schema: i64&) -> bool {
    if acl::next(input).raw != "env_lock" || acl::next(input).tag != '{' { return invalid("expected one env_lock block"); }
    var target: u8[>..] = [];
    loop {
        let key = acl::next(input);
        if key.tag == '}' { break; }
        if key.tag != 'w' { return invalid("expected env_lock with schema and platform attributes"); }
        if key.raw == "tool" {
            var name: u8[>..] = [];
            if !text(input, name) || name.len > 255 || !envcommand::name_ok(name, true) ||
               acl::next(input).tag != '{' { return invalid("tool requires one name"); }
            var row = Block { start: input.at, sequence: blocks.len, .. };
            row.name = name[..];
            if !acl::group(input, '{') { return invalid("invalid locked tool fields"); }
            blocks.push(row);
        } else {
            if acl::next(input).tag != '=' { return invalid("expected env_lock with schema and platform attributes"); }
            if key.raw == "platform" && target.len == 0 {
                if !text(input, target) || target.len == 0 { return invalid("missing string attribute: platform"); }
            } else if key.raw == "schema" && schema == 0 {
                var label: u8[>..] = [];
                if !text(input, label) { return invalid("missing string attribute: schema"); }
                for n in 1..5 { if label[..] == str("aster.env-lock.v", n)[..] { schema = n; break; } }
                if schema == 0 { return invalid("unsupported lock schema"); }
            } else { return invalid("expected env_lock with schema and platform attributes"); }
        }
    }
    if acl::next(input).tag != 0 || schema == 0 || target.len == 0 { return invalid("expected one env_lock block"); }
    let actual = platform(identity);
    if target[..] != actual[..] { return fail(str("env lock platform is ", target[..], "; this binary targets ", actual[..])); }
    sort(blocks[..]) { a, b =>
        let cmp = compare(a.name, b.name);
        cmp < 0 || (cmp == 0 && a.sequence < b.sequence)
    }
    if schema != 4 {
        for i in 1..blocks.len { if blocks[i].name[..] == blocks[i-1].name[..] { return invalid("duplicate locked tool"); } }
    }
    return true;
}

fn archive(input: acl::Scanner&, files: toolcheck::Contents&) -> bool {
    if files.files.len > 0 || files.archive.len > 0 || acl::next(input).tag != '{' { return false; }
    for _ in 2 {
        let key = acl::next(input);
        var hash: u8[>..] = [];
        if acl::next(input).tag != '=' || !text(input, hash) || !toolstore::digest(hash) { return false; }
        if key.raw == "sha256" && files.archive.len == 0 { files.archive = hash[..]; }
        else if key.raw == "record_sha256" && files.record.len == 0 { files.record = hash[..]; }
        else { return false; }
    }
    return acl::next(input).tag == '}';
}

fn fields(input: acl::Scanner&, data: Fields&, files: toolcheck::Contents&, schema: i64) -> bool {
    loop {
        let key = acl::next(input);
        if key.tag == '}' { break; }
        if key.tag != 'w' { return false; }
        if key.raw == "file" {
            var name: u8[>..] = [];
            var sha: u8[>..] = [];
            if !text(input, name) || acl::next(input).tag != '{' || acl::next(input).raw != "sha256" ||
               acl::next(input).tag != '=' || !text(input, sha) || !toolcheck::add(files, name, sha) ||
               acl::next(input).tag != '}' { return false; }
        } else if key.raw == "archive" {
            if schema < 3 || !archive(input, files) { return false; }
        } else {
            var field: u8[>..] = [];
            if acl::next(input).tag != '=' || !text(input, field) || field.len == 0 { return false; }
            if key.raw == "version" && data.version.len == 0 && toolstore::valid_version(field) { data.version = field[..]; }
            else if key.raw == "spec" && data.spec.len == 0 && field.len <= data.spec.cap { data.spec = field[..]; }
            else if key.raw == "executable" && data.executable.len == 0 && field.len <= data.executable.cap { data.executable = field[..]; }
            else if key.raw == "request" && data.request.len == 0 && field.len <= data.request.cap { data.request = field[..]; }
            else if schema > 1 && key.raw == "selector" && data.selector.len == 0 && field.len <= data.selector.cap { data.selector = field[..]; }
            else { return false; }
        }
    }
    if data.version.len == 0 || data.spec.len == 0 || data.executable.len == 0 || data.request.len == 0 ||
       !toolcheck::order(files) { return false; }
    if schema == 1 { return data.request[..] == "latest" || data.request[..] == data.version[..]; }
    let request = data.request[..];
    let selector = data.selector[..];
    if selector.len == 0 || request == "system" ||
       (contains(request, ':') && !starts_with(request, "prefix:") && !starts_with(request, "sub-")) { return false; }
    if starts_with(request, "prefix:") && !toolversion::matches(request[7..], data.version) { return false; }
    if selector == "latest" { return true; }
    let query = if starts_with(selector, "prefix:") { selector[7..] } else { selector };
    return toolstore::valid_version(query) && toolversion::matches(query, data.version);
}

fn discover(project: const u8[:]) -> u8[>..] {
    var dir = project;
    loop {
        let file = config::join_path(dir, ".aster/env.lock.acl");
        if stat_kind(file, false) != 0 { return file; }
        let parent = path::dir(dir);
        if parent.len == 0 || parent == dir { break; }
        dir = parent;
    }
    return str("");
}

fn resolve(root: const u8[:], project: const u8[:], identity: const u8[:],
           declared: const envcommand::Declarations&, pinned: envcommand::Declarations&) -> bool {
    let file = discover(project);
    if file.len == 0 { return fail(MISSING); }
    var raw: u8[>..] = [];
    if stat_size(file, false) > MAX_FILE { return invalid("lock exceeds 1 MiB"); }
    if !store::read_bounded(file, MAX_FILE, raw) || !unicode::valid_utf8(raw) { return invalid("cannot read project lock"); }
    var input = acl::Scanner { source: raw[..], .. };
    var blocks: Block[>..] = [];
    var schema = 0;
    if !index(input, identity, blocks, schema) { return false; }
    var pos = 0;
    var remaining: i64 = toolcheck::MAX_BYTES;
    for row in declared.entries {
        if !row.tool || row.removed { continue; }
        let name = declared.data[row.name.start..row.name.end];
        let first = pinned.values.len;
        for j in row.first..row.first+row.count {
            if pos >= blocks.len || blocks[pos].name[..] != name { return fail(DRIFT); }
            input.at = blocks[pos].start;
            pos++;
            var data = Fields { .. };
            var expected = toolcheck::Contents { .. };
            if !fields(input, data, expected, schema) { return invalid("invalid locked tool fields"); }
            let item = declared.values[j];
            if data.request[..] != declared.data[item.start..item.end] ||
               data.spec[..] != toolstore::catalog(name) || data.executable[..] != name { return fail(DRIFT); }
            var actual = toolcheck::Contents { .. };
            var receipt = toolstore::Receipt { .. };
            if !toolstore::load(receipt, root, name, data.version) {
                return fail(str("tool not installed: ", name, "@", data.version[..], " (downloads disabled)"));
            }
            if receipt.spec[..] != data.spec[..] || receipt.executable[..] != data.executable[..] ||
               !toolcheck::inspect(root, receipt, actual, remaining) || !toolcheck::same(expected, actual) {
                return mismatch(name);
            }
            envcommand::add_value(pinned, data.version);
        }
        envcommand::add_entry(pinned, true, name, first);
    }
    if pos != blocks.len { return fail(DRIFT); }
    return true;
}

fn capture(root: const u8[:], project: const u8[:], identity: const u8[:],
           declared: const envcommand::Declarations&, machine: bool) -> i32 {
    let platform_id = platform(identity);
    if platform_id.len == 0 { return cmdout::fail("unsupported lock platform"); }
    let file = config::join_path(project, ".aster/env.lock.acl");
    var multi = false;
    for entry in declared.entries {
        if entry.tool && !entry.removed && entry.count > 1 { multi = true; break; }
    }
    var acl = str("env_lock {\n  platform = ", value::quoted(platform_id),
        "\n  schema = \"aster.env-lock.", if multi { "v4" } else { "v3" }, "\"\n");
    var out: u8[>..] = [];
    if machine { format(out, "{\"path\":", value::quoted(file), ",\"tools\":["); }
    var remaining: i64 = toolcheck::MAX_BYTES;
    var count = 0;
    for entry in declared.entries {
        if !entry.tool || entry.removed { continue; }
        let name = declared.data[entry.name.start..entry.name.end];
        if toolstore::catalog(name).len == 0 { return cmdout::fail(str("unknown tool: ", name)); }
        for j in entry.first..entry.first+entry.count {
            let value_span = declared.values[j];
            let request = declared.data[value_span.start..value_span.end];
            if request == "system" || (contains(request, ':') && !starts_with(request, "sub-") && !starts_with(request, "prefix:")) {
                return cmdout::fail(str("unsupported tool version request: ", request));
            }
            var receipt = toolstore::Receipt { .. };
            var layout = toolstore::Layout { .. };
            if !toolstore::resolve(root, name, request, receipt, layout) {
                return cmdout::fail(str("tool not installed: ", name, "@", request, " (downloads disabled)"));
            }
            if stat_kind(toolstore::receipt_path(root, receipt, ".archive.json"), false) == 0 &&
               stat_kind(toolstore::receipt_path(root, receipt, ".files.json"), false) == 0 {
                return cmdout::fail(str("installation manifest missing for ", name, "@", receipt.version[..],
                    "; reinstall this version before creating a lock"));
            }
            var files = toolcheck::Contents { .. };
            if !toolcheck::inspect(root, receipt, files, remaining) { mismatch(name); return 1; }
            if machine {
                if count > 0 { out.push(','); }
                format(out, "{\"name\":", value::quoted(name), ",\"version\":", value::quoted(receipt.version),
                    ",\"executable\":", value::quoted(receipt.executable), "}");
            }
            count++;
            format(acl, "  tool ", value::quoted(name), " {\n    executable = ", value::quoted(receipt.executable),
                "\n    request = ", value::quoted(request), "\n    selector = ", value::quoted(layout.selector),
                "\n    spec = ", value::quoted(receipt.spec), "\n    version = ", value::quoted(receipt.version), "\n");
            if files.archive.len > 0 {
                format(acl, "    archive {\n      record_sha256 = \"", files.record[..],
                       "\"\n      sha256 = \"", files.archive[..], "\"\n    }\n");
            } else {
                for member in files.files {
                    format(acl, "    file ", value::quoted(files.paths[member.first..member.end]),
                        " {\n      sha256 = \"", member.sha[..], "\"\n    }\n");
                }
            }
            acl.append("  }\n");
            if acl.len >= MAX_FILE { invalid("lock exceeds 1 MiB"); return 1; }
        }
    }
    acl.push('}');
    if !os::make_dir_all(path::dir(file)) || !write_file_atomic(file, acl) { return cmdout::fail("write project lock"); }
    if machine { out.append("]}\n"); }
    else { format(out, "Locked ", count, " tools in ", file[..], ".\n"); }
    return cmdout::write(out);
}
