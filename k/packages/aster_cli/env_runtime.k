// Activation and exec consume the same merged declarations and selected
// tool directories. Only the output syntax differs between shells.
namespace envrun;
import std;
import os;
import path;
import text.unicode;
import aster_os;
import aster_core.config_paths;
import aster_core.store_files;
import .auth_cache;
import .env_command;
import .env_sources;
import .tool_store;
import .tool_release;
import .tool_shims;
import .tool_lock;
import .command_args;
import .command_output;

enum Origin { Managed, System, Path }

struct Selection {
    receipt: toolstore::Receipt = toolstore::Receipt { .. },
    origin: Origin = .Managed,
    request: envcommand::Span = envcommand::Span { .. },
    program: envcommand::Span = envcommand::Span { .. },
}

root struct Context {
    records: Selection[>..] = [],
    data: u8[>..] = [],
    home: u8[>..] = [],
    store: u8[>..] = [],
    project: u8[>..] = [],
    search: u8[>..] = [],
    has_path: bool = false,
    windows: bool = false,
    offline: bool = false,
    locked: bool = false,
    identity: u8[>..] = [],
}

fn open(ctx: Context&, doc: envcommand::Declarations&, declarations: bool = true, home: const u8[:] = "") -> bool {
    account::startup(false);
    ctx.home = if home.len > 0 { str(home) } else { store::product_home() };
    let location = config::join_path(ctx.home, "tools");
    var host: u8[>..] = [];
    if !host_os(host) || !cwd(ctx.project) { cmdout::fail("current directory"); return false; }
    ctx.windows = host[..] == "windows";
    if !os::make_dir_all(location) || stat_kind(location, false) != 2 || !realpath(location, ctx.store) {
        cmdout::fail("cannot open tool store");
        return false;
    }
    if !declarations { return true; }
    return envcommand::read(doc, config::join_path(ctx.home, "env.acl")) &&
        envcommand::ancestors(doc, ctx.project) && envcommand::merge(doc);
}

fn select(ctx: Context&, doc: const envcommand::Declarations&, install: bool = false, inherited: bool = true) -> bool {
    for item in doc.entries {
        if !item.tool || item.removed { continue; }
        let name = doc.data[item.name.start..item.name.end];
        let root = declaration_root(ctx, doc, item.layer);
        for j in item.first..item.first+item.count {
            let val = doc.values[j];
            if !choose(ctx, name, doc.data[val.start..val.end], root, install) { return false; }
        }
    }
    if inherited { inherit_search(ctx); }
    return true;
}

fn declaration_root(ctx: const Context&, doc: const envcommand::Declarations&, layer: i64) -> u8[>..] {
    var seen = 0;
    for file in split(doc.sources, 0) {
        if file.len == 0 { continue; }
        seen++;
        if seen != layer { continue; }
        if file == config::join_path(ctx.home, "env.acl")[..] { return config::home(); }
        return str(path::dir(path::dir(file)));
    }
    return str(ctx.project[..]);
}

fn append_bin(layout: toolstore::Layout&, directory: const u8[:]) {
    layout.bins.append(directory);
    layout.bins.push(0);
}

fn error(message: const u8[:]) -> bool {
    cmdout::fail(message);
    return false;
}

fn external(ctx: const Context&, layout: toolstore::Layout&, request: const u8[:], spec: const u8[:], root: const u8[:]) -> bool {
    let path = request[5..];
    var target: u8[>..] = [];
    if path == "~" || starts_with(path, "~/") {
        let user = config::home();
        if user.len == 0 { return error("invalid environment declaration: cannot expand ~/ without a home directory"); }
        target.append(user[..]);
        if path.len > 1 { target.append(path[1..]); }
    } else if path::is_abs(path) { target.append(path); }
    else {
        if root.len == 0 { return error("invalid environment declaration: relative tool path has no declaration root"); }
        target = config::join_path(root, path);
    }
    var base: u8[>..] = [];
    if !realpath(target, base) { return error(str("resolve external tool root failed at ", target[..], ": no such file or directory")); }
    if !is_dir(base) { return error(str("inspect external tool root failed at ", base[..], ": external tool root must be a directory")); }
    let bin = config::join_path(base, "bin");
    layout.program.append(base[..]);
    if spec == "core:node" { append_bin(layout, if ctx.windows { base[..] } else { bin[..] }); }
    else if starts_with(spec, "pipx:") {
        if ctx.windows { append_bin(layout, config::join_path(base, "Scripts")); }
        else { append_bin(layout, bin); }
    } else if starts_with(spec, "npm:") {
        let local = config::join_path(base, "node_modules/.bin");
        if is_dir(local) { append_bin(layout, local); }
        if is_dir(bin) { append_bin(layout, bin); }
        if layout.bins.len == 0 { append_bin(layout, base); }
    } else if starts_with(spec, "github:") {
        let app = config::join_path(base, "Contents/MacOS");
        if is_dir(bin) { append_bin(layout, bin); }
        else if is_dir(app) { append_bin(layout, app); }
        else { append_bin(layout, base); }
    } else { return error(str("unsupported tool version request: ", request)); }
    return true;
}

fn choose(ctx: Context&, name: const u8[:], request: const u8[:], root: const u8[:], install: bool, implicit: bool = false) -> bool {
    let spec = toolstore::catalog(name);
    if spec.len == 0 { return error(str("unknown tool: ", name)); }
    if !envcommand::version(request, 0) { return error(str("invalid tool version: ", request)); }
    var s = Selection { .. };
    var layout = toolstore::Layout { .. };
    s.request = envcommand::Span { start: ctx.data.len, end: ctx.data.len + request.len };
    ctx.data.append(request);
    if ctx.locked {
        if !toolstore::load(s.receipt, ctx.store, name, request) || s.receipt.spec[..] != spec ||
           s.receipt.executable[..] != name || !toolstore::layout(ctx.store, s.receipt, layout) {
            return error(str("installed or downloaded files do not match env lock for ", name));
        }
    } else if request == "system" || starts_with(request, "path:") {
        s.receipt.name = name;
        s.receipt.executable = name;
        s.receipt.spec = spec;
        if request == "system" { s.origin = .System; }
        else {
            s.origin = .Path;
            if !external(ctx, layout, request, spec, root) { return false; }
        }
    } else if !toolstore::resolve(ctx.store, name, request, s.receipt, layout, implicit) {
        if layout.reason.len > 0 { return error(layout.reason); }
        if install && !ctx.offline && starts_with(spec, "pipx:") { return error("tool runtime is missing: uv"); }
        if !install || ctx.offline {
            return error(str("tool not installed: ", name, "@", request, if install { " (downloads disabled)" } else { "" }));
        }
        if !toolrelease::acquire(ctx.store, name, request, ctx.identity, ctx.windows, s.receipt, layout) { return false; }
    }
    let delimiter: u8 = if ctx.windows { ';' } else { ':' };
    for dir in split(layout.bins[..], 0) {
        if dir.len == 0 { continue; }
        if ctx.has_path { ctx.search.push(delimiter); }
        if contains(dir, delimiter) {
            if !ctx.windows { return error("managed PATH: path segment contains separator"); }
            format(ctx.search, "\"", dir, "\"");
        } else { ctx.search.append(dir); }
        ctx.has_path = true;
    }
    s.program = envcommand::Span { start: ctx.data.len, end: ctx.data.len + layout.program.len };
    ctx.data.append(layout.program[..]);
    ctx.records.push(s);
    return true;
}

fn inherit_search(ctx: Context&) {
    var inherited: u8[>..] = [];
    if env("PATH", inherited) {
        let shims = config::join_path(ctx.store, "shims");
        let installs = config::join_path(ctx.store, "installs");
        let delimiter: u8 = if ctx.windows { ';' } else { ':' };
        var start = 0;
        var quoted = false;
        for i in inherited.len + 1 {
            if i < inherited.len {
                if ctx.windows && inherited[i] == '"' { quoted = !quoted; }
                if quoted || inherited[i] != delimiter { continue; }
            }
            let dir = inherited[start..i];
            start = i + 1;
            if managed(dir, shims, ctx.windows) || managed(dir, installs, ctx.windows) { continue; }
            if ctx.has_path { ctx.search.push(delimiter); }
            ctx.search.append(dir);
            ctx.has_path = true;
        }
        ctx.has_path = true;
    }
}

fn managed(dir: const u8[:], base: const u8[:], windows: bool) -> bool {
    if dir.len < base.len { return false; }
    for i in base.len {
        if base[i] != dir[i] && !(windows && path::is_sep(base[i]) && path::is_sep(dir[i])) { return false; }
    }
    return dir.len == base.len || dir[base.len] == '/' || (windows && dir[base.len] == '\\');
}

fn path_variable(name: const u8[:], windows: bool) -> bool {
    if !windows { return name == "PATH"; }
    var lower = str(name);
    to_lower(lower[..]);
    return lower[..] == "path";
}

fn activate(start: i32) -> i32 {
    var args = cmdargs::Args { .. };
    let result = cmdargs::parse(args, "activate", start);
    if result >= 0 { return result; }
    var ctx = Context { .. };
    var doc = envcommand::Declarations { .. };
    if !open(ctx, doc) { return 1; }
    var shell = str(cmdargs::get(args, "shell"));
    if !cmdargs::has(args, "shell") {
        var setting: u8[>..] = [];
        if env("SHELL", setting) && setting.len > 0 { shell.append(path::base(setting)); }
        else { shell.append(if ctx.windows { "powershell" } else { "bash" }); }
    }
    to_lower(shell[..]);
    let fish = shell[..] == "fish";
    let power = shell[..] == "pwsh" || shell[..] == "pwsh.exe" || shell[..] == "powershell" || shell[..] == "powershell.exe";
    if !fish && !power && shell[..] != "sh" && shell[..] != "bash" && shell[..] != "zsh" {
        return cmdout::fail(str("unsupported activation shell: ", shell[..], "; expected sh, bash, zsh, fish, or PowerShell"));
    }
    if !select(ctx, doc) { return 1; }
    if !unicode::valid_utf8(ctx.search) { return cmdout::fail("activation variable value is not UTF-8"); }
    var out: u8[>..] = [];
    if ctx.has_path { emit(out, "PATH", ctx.search, fish, power); }
    for item in doc.entries {
        if item.tool || item.removed { continue; }
        let name = doc.data[item.name.start..item.name.end];
        if path_variable(name, ctx.windows) { continue; }
        let val = doc.values[item.first];
        emit(out, name, doc.data[val.start..val.end], fish, power);
    }
    return cmdout::write(out);
}

fn emit(out: u8[>..]&, name: const u8[:], data: const u8[:], fish: bool, power: bool) {
    if fish { format(out, "set -gx ", name, " '"); }
    else if power { format(out, "$env:", name, " = '"); }
    else { format(out, "export ", name, "='"); }
    var i = 0;
    while i < data.len {
        let byte = data[i];
        if power && byte == 0xE2 && i + 2 < data.len && data[i + 1] == 0x80 && data[i + 2] >= 0x98 && data[i + 2] <= 0x9B {
            // PowerShell treats Unicode U+2018..U+201B as single-quote delimiters.
            out.append(data[i..i + 3]);
            out.append(data[i..i + 3]);
            i += 3;
            continue;
        }
        if byte == '\'' {
            if fish { out.append("\\'"); }
            else if power { out.append("''"); }
            else { out.append("'\"'\"'"); }
        } else if fish && byte == '\\' { out.append("\\\\"); }
        else { out.push(byte); }
        i++;
    }
    out.append("'\n");
}

struct Pin { first: i64, end: i64, version: i64, last: i64 }

fn execute(start: i32, identity: const u8[:]) -> i32 {
    var args = cmdargs::Args { .. };
    let parsed = cmdargs::parse(args, "exec", start);
    if parsed >= 0 { return parsed; }
    var pins: Pin[>..] = [];
    let data = args.bytes[..];
    for item in args.entries {
        if grammar::option(item.index).id != "tools" { continue; }
        let raw = data[item.first..item.end];
        let split = find(raw, "@");
        if split == 0 || (split >= 0 && split + 1 == raw.len) {
            account::startup(false);
            return cmdout::fail(str("invalid tool pin: ", raw));
        }
        let end = if split < 0 { item.end } else { item.first + split };
        if toolstore::catalog(data[item.first..end]).len == 0 {
            account::startup(false);
            return cmdout::fail(str("unknown tool: ", data[item.first..end]));
        }
        pins.push(Pin { first: item.first, end: end, version: if split < 0 { item.end } else { end + 1 }, last: item.end });
    }
    var ctx = Context { .. };
    var doc = envcommand::Declarations { .. };
    if !open(ctx, doc) { return 1; }
    ctx.identity.append(identity);
    if pins.len > 0 {
        sort(pins[..]) { a, b =>
            let order = compare(data[a.first..a.end], data[b.first..b.end]);
            order < 0 || (order == 0 && a.first < b.first)
        }
        doc.layer++;
        var i = 0;
        while i < pins.len {
            let name = data[pins[i].first..pins[i].end];
            let first = doc.values.len;
            while i < pins.len && data[pins[i].first..pins[i].end] == name {
                let pin = pins[i];
                let request = if pin.last == pin.version { "latest" } else { data[pin.version..pin.last] };
                var repeated = false;
                for j in first..doc.values.len {
                    let prev = doc.values[j];
                    if doc.data[prev.start..prev.end] == request { repeated = true; break; }
                }
                if !repeated { envcommand::add_value(doc, request); }
                i++;
            }
            envcommand::add_entry(doc, true, name, first);
        }
        if !envcommand::merge(doc) { return 1; }
    }
    return launch(ctx, doc, args);
}

fn locked(ctx: Context&, doc: const envcommand::Declarations&) -> bool {
    var pinned = envcommand::Declarations { .. };
    if !toollock::resolve(ctx.store, ctx.project, ctx.identity, doc, pinned) { return false; }
    ctx.locked = true;
    return select(ctx, pinned);
}

fn launch(ctx: Context&, doc: const envcommand::Declarations&, args: const cmdargs::Args&) -> i32 {
    let data = args.bytes[..];
    let no_install = cmdargs::has(args, "no_install");
    let offline = cmdargs::has(args, "offline");
    ctx.offline = offline;
    if cmdargs::has(args, "locked") {
        if !locked(ctx, doc) { return 1; }
    } else if !select(ctx, doc, !no_install) { return 1; }
    if !no_install && !offline && !ctx.windows {
        for row in ctx.records {
            if row.origin == .Managed {
                if toolshims::rebuild(ctx.home, ctx.store) < 0 { return cmdout::fail("refresh command shims"); }
                break;
            }
        }
    }
    let program = cmdargs::get(args, "command");
    let executable = locate(ctx, program);
    if executable.len == 0 {
        return cmdout::fail(str("locate exec command failed at ", program, ": entity not found: entity not found"));
    }
    if !envsources::track(ctx.store, doc.sources, ctx.windows) { return 1; }
    var argv: u8[>..] = [];
    var count = 0;
    for item in args.entries {
        if grammar::option(item.index).id != "command" { continue; }
        argv.append(if count == 0 { executable[..] } else { data[item.first..item.end] });
        argv.push(0);
        count++;
    }
    argv.push(0);
    if ctx.has_path && !setenv("PATH", ctx.search) { return cmdout::fail("cannot set managed PATH"); }
    for item in doc.entries {
        if item.tool || item.removed { continue; }
        let name = doc.data[item.name.start..item.name.end];
        if path_variable(name, ctx.windows) { continue; }
        let val = doc.values[item.first];
        if !setenv(name, doc.data[val.start..val.end]) { return cmdout::fail(str("cannot set environment variable ", name)); }
    }
    let status = duplex::inherit(argv, count);
    if status < 0 { return cmdout::fail(str("failed to exec ", program)); }
    return status;
}

fn locate(ctx: const Context&, program: const u8[:]) -> u8[>..] {
    if program.len == 0 || contains(program, 0) { return str(""); }
    if contains(program, '/') || (ctx.windows && contains(program, '\\')) {
        let file = if path::is_abs(program) { str(program) } else { config::join_path(ctx.project, program) };
        return candidate(file, ctx.windows);
    }
    if !ctx.has_path { return str(""); }
    let sep: u8 = if ctx.windows { ';' } else { ':' };
    var first = 0;
    var quoted = false;
    for i in ctx.search.len + 1 {
        if i < ctx.search.len {
            if ctx.windows && ctx.search[i] == '"' { quoted = !quoted; }
            if quoted || ctx.search[i] != sep { continue; }
        }
        var folder = ctx.search[first..i];
        first = i + 1;
        if ctx.windows && folder.len >= 2 && folder[0] == '"' && folder[folder.len-1] == '"' {
            folder = folder[1..folder.len-1];
        }
        let file = config::join_path(if folder.len > 0 { folder } else { ctx.project[..] }, program);
        let found = candidate(file, ctx.windows);
        if found.len > 0 { return copy(found); }
    }
    return str("");
}

fn candidate(file: const u8[:], windows: bool) -> u8[>..] {
    if duplex::executable_file(file) { return str(file); }
    if windows {
        var suffixes: u8[>..] = [];
        if !env("PATHEXT", suffixes) { suffixes.append(".COM;.EXE;.BAT;.CMD"); }
        for ext in split(suffixes, ';') {
            if !starts_with(ext, ".") || contains(ext, '\\') || contains(ext, '/') { continue; }
            let path = str(file, ext);
            if duplex::executable_file(path) { return copy(path); }
        }
    }
    return str("");
}
