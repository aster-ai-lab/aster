// Query an installed language server using saved workspace files.
// A query owns its process. No editor arguments, workspace build command,
// language-server plugin, initialization script or path is executed as a shell.
namespace intelligence;
import std;
import path;
import os;
import crypto;
import url;
import text.unicode;
import fs;
import json;
import sync;
import .stdio_rpc;
import .workspace;
import .value;
import .store;
import .permission_rules;

fn language(file: const u8[:]) -> const u8[:] {
    if ends_with(file, ".k") { return "k"; }
    if ends_with(file, ".ts") || ends_with(file, ".mts") || ends_with(file, ".cts") { return "typescript"; }
    if ends_with(file, ".js") || ends_with(file, ".mjs") || ends_with(file, ".cjs") { return "javascript"; }
    if ends_with(file, ".tsx") { return "typescriptreact"; }
    if ends_with(file, ".jsx") { return "javascriptreact"; }
    if ends_with(file, ".c") || ends_with(file, ".h") { return "c"; }
    if ends_with(file, ".cpp") || ends_with(file, ".cxx") || ends_with(file, ".cc") ||
       ends_with(file, ".hpp") || ends_with(file, ".hh") { return "cpp"; }
    return "";
}

fn uri(file: const u8[:]) -> u8[>..] {
    var out = str("file://");
    if file.len > 1 && file[1] == ':' { out.push('/'); }
    var first = 0;
    for c, i in file {
        if c == '/' || c == '\\' || (i == 1 && c == ':') {
            url::percent_encode(file[first..i], out);
            out.push(if c == ':' { ':' } else { '/' });
            first = i + 1;
        }
    }
    url::percent_encode(file[first..], out);
    return out;
}

fn external_file(workspace: const u8[:], candidate: const u8[:], out: u8[>..]&) -> bool {
    var file: u8[>..] = [];
    if !path::is_abs(candidate) || !realpath(candidate, file) || stat_kind(file, false) != 1 { return false; }
    let base = permissions::lowercase(workspace);
    let full = permissions::lowercase(file);
    if base.len == 0 || (starts_with(full[..], base[..]) &&
       (full.len == base.len || path::is_sep(base[base.len - 1]) || path::is_sep(full[base.len]))) { return false; }
    out.append(file[..]);
    return true;
}

fn executable(workspace: const u8[:], name: const u8[:], out: u8[>..]&) -> bool {
    var search: u8[>..] = [];
    var system: u8[>..] = [];
    host_os(system);
    let windows = system[..] == "windows";
    if !env("PATH", search) { return false; }
    for dir in split(search[..], if windows { ';' } else { ':' }) {
        if !path::is_abs(dir) { continue; }
        let candidate = str(dir, "/", name, if windows { ".exe" } else { "" });
        var file: u8[>..] = [];
        if !external_file(workspace, candidate, file) ||
            (!windows && (stat_mode(file, false) & 73) == 0) { continue; }
        out.append(file[..]);
        return true;
    }
    return false;
}

// Resolve the actual module files, including npm's Windows layout. Never
// execute a package-manager shim or allow workspace TypeScript discovery to
// select the tsserver process. No package installation occurs at query time.
fn ts_module(workspace: const u8[:], name: const u8[:], file: const u8[:], out: u8[>..]&) -> bool {
    var executable_file: u8[>..] = [];
    if executable(workspace, name, executable_file) {
        let package = path::dir(path::dir(executable_file));
        if external_file(workspace, str(package, "/lib/", file), out) { return true; }
    }
    var search: u8[>..] = [];
    var system: u8[>..] = [];
    host_os(system);
    if !env("PATH", search) { return false; }
    let package_name = if name == "tsserver" { "typescript" } else { name };
    for dir in split(search, if system[..] == "windows" { ';' } else { ':' }) {
        if !path::is_abs(dir) { continue; }
        for prefix in ["/../", "/node_modules/", "/../lib/node_modules/"] {
            if external_file(workspace, str(dir, prefix, package_name, "/lib/", file), out) { return true; }
        }
    }
    return false;
}

fn typescript(workspace: const u8[:], command: u8[>..]&, options: u8[>..]&) -> bool {
    var cli: u8[>..] = [];
    var ts: u8[>..] = [];
    if !executable(workspace, "node", command) ||
       !ts_module(workspace, "typescript-language-server", "cli.mjs", cli) ||
       !ts_module(workspace, "tsserver", "tsserver.js", ts) ||
       !ends_with(ts[..], "tsserver.js") { return false; }
    var manifest: u8[>..] = [];
    if !external_file(workspace, str(path::dir(path::dir(ts)), "/package.json"), manifest) { return false; }
    var data: u8[>..] = [];
    if !store::read_bounded(manifest, 262144, data) { return false; }
    var nodes: json::Node[>..] = [];
    var buffer: u8[>..] = [];
    let pkg, err = json::parse(data, nodes, buffer);
    if err.len > 0 || value::text(pkg, "name") != "typescript" || value::text(pkg, "version").len == 0 { return false; }
    format(command, "\0", cli[..], "\0--stdio\0\0");
    format(options, ""","initializationOptions":{"disableAutomaticTypingAcquisition":true,"tsserver":{"useSyntaxServer":"never","path":""",
        value::quoted(ts)[..], "}}");
    return true;
}

fn launch(peer: rpc::Peer&, workspace: const u8[:], file: const u8[:], text: const u8[:], private_dir: const u8[:],
          token: sync::CancelToken, timeout: i64) -> bool {
    let lang = language(file);
    var command: u8[>..] = [];
    var options: u8[>..] = [];
    if lang.len == 0 { return false; }
    if starts_with(lang, "typescript") || starts_with(lang, "javascript") {
        if !typescript(workspace, command, options) { return false; }
    } else if lang == "k" {
        if !executable(workspace, "k", command) { return false; }
        command.append("\0lsp\0--stdio\0\0");
    } else {
        if !executable(workspace, "clangd", command) { return false; }
        command.append("\0--log=error\0--enable-config=false\0--background-index=false\0--clang-tidy=false\0--pch-storage=memory\0--compile-commands-dir=");
        command.append(private_dir);
        command.append("\0\0");
    }
    if !rpc::open(peer, command, private_dir, token, timeout, true) { return false; }
    peer.document.append(uri(file)[..]);
    let root = value::quoted(uri(workspace));
    let init = str("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"processId\":null,\"rootUri\":", root[..], options[..],
        ""","capabilities":{"general":{"positionEncodings":["utf-16"]},"textDocument":{"documentSymbol":{"hierarchicalDocumentSymbolSupport":true},"publishDiagnostics":{"relatedInformation":false}}}}}""");
    var caps: u8[>..] = [];
    if !rpc::send(peer, init) || !rpc::reply(peer, 1, caps) ||
       !rpc::send(peer, """{"jsonrpc":"2.0","method":"initialized","params":{}}""") { return false; }
    let opened = str("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":", value::quoted(peer.document)[..],
        ",\"languageId\":\"", lang, "\",\"version\":1,\"text\":", value::quoted(text)[..], "}}}");
    return rpc::send(peer, opened);
}

fn line_at(text: const u8[:], line: i64) -> const u8[:], bool {
    var start = 0;
    var row = 0;
    for ch, i in text {
        if ch == '\n' {
            if row == line { return text[start..if i > start && text[i - 1] == '\r' { i - 1 } else { i }], true; }
            row++;
            start = i + 1;
        }
    }
    return text[start..], row == line;
}

fn valid_position(text: const u8[:], line: i64, col: i64) -> bool {
    if line < 0 || col < 0 || line > text.len || col > text.len { return false; }
    let row, found = line_at(text, line);
    if !found { return false; }
    var offset = 0;
    var valid = col == 0;
    each_utf8(row) { cp =>
        offset += if cp > 65535 { 2 } else { 1 };
        if offset == col { valid = true; }
    }
    return valid;
}

fn operation(tool: const u8[:], op: const u8[:]) -> const u8[:] {
    if tool == "code_diagnostics" { return "diagnostics"; }
    if tool == "code_symbols" && (op == "outline" || op == "search") { return "documentSymbol"; }
    if tool == "code_navigation" {
        if op == "implementations" { return "implementation"; }
        if op == "definition" || op == "declaration" || op == "references" { return op; }
    }
    return "";
}

fn ask(peer: rpc::Peer&, method: const u8[:], text: const u8[:], args: json::Node?, response: u8[>..]&) -> bool {
    if method == "diagnostics" { return rpc::reply(peer, -1, response); }
    var request = str("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/", method,
        "\",\"params\":{\"textDocument\":{\"uri\":", value::quoted(peer.document)[..], "}");
    if method != "documentSymbol" {
        let line = value::number(args, "line", -1);
        let character = value::number(args, "character", -1);
        if !valid_position(text, line, character) { return false; }
        format(request, ",\"position\":{\"line\":", line, ",\"character\":", character, "}");
        if method == "references" { request.append(",\"context\":{\"includeDeclaration\":true}"); }
    }
    request.append("}}");
    return rpc::send(peer, request) && rpc::reply(peer, 2, response);
}

fn kind(number: i64) -> const u8[:] {
    let labels = ["unknown","file","module","namespace","package","class","method","property","field","constructor","enum","interface",
                  "function","variable","constant","string","number","boolean","array","object","key","null","enum_member","struct",
                  "event","operator","type_parameter"];
    if number < 0 || number >= labels.len { return "unknown"; }
    return labels[number];
}

fn severity(number: i64) -> const u8[:] {
    if number == 1 { return "error"; }
    if number == 2 { return "warning"; }
    if number == 3 { return "information"; }
    if number == 4 { return "hint"; }
    return "unknown";
}

root struct Results {
    body: u8[>..] = [],
    limit: i64,
    count: i64 = 0,
    truncated: bool = false,
    query: u8[>..] = [],
    snapshot: u8[>..] = [],
    scanned: i64 = 0,
}

fn append_result(results: Results&, item: const u8[:]) {
    if results.count >= results.limit || results.body.len + item.len > 262144 { results.truncated = true; return; }
    if results.count > 0 { results.body.push(','); }
    results.body.append(item);
    results.count++;
}

recursive fn symbols(results: Results&, items: json::Node?, path_name: const u8[:], text: const u8[:], parent: const u8[:], depth: i64) {
    if depth > 32 { results.truncated = true; return; }
    guard items else { return; }
    json::each(items) { item =>
        if results.truncated || results.body.len > 262144 || results.count >= results.limit { results.truncated = true; return; }
        let name = value::text(item, "name");
        var span = json::member(item, "range");
        if !span { span .= json::member(json::member(item, "location"), "range"); }
        var selection = json::member(item, "selectionRange");
        if !selection { selection .= span; }
        let children = json::member(item, "children");
        if results.query.len == 0 {
            if results.body.len > 0 && results.body[results.body.len - 1] != '[' { results.body.push(','); }
            results.count++;
            format(results.body, "{\"name\":", value::quoted(name)[..], ",\"kind\":\"", kind(value::number(item, "kind")), "\"",
                ",\"detail\":", value::encode(json::member(item, "detail"))[..], ",\"range\":", value::encode(span)[..],
                ",\"selection_range\":", value::encode(selection)[..], ",\"children\":[");
            if children { symbols(results, children, path_name, text, name, depth + 1); }
            results.body.append("]}");
        } else {
            if find(permissions::lowercase(name)[..], results.query[..]) >= 0 {
                let line, ok = line_at(text, value::number(json::member(span, "start"), "line", -1));
                append_result(results, str("{\"name\":", value::quoted(name)[..], ",\"kind\":\"", kind(value::number(item, "kind")), "\"",
                    ",\"container_name\":", value::quoted(parent)[..], ",\"location\":{\"path\":", value::quoted(path_name)[..],
                    ",\"range\":", value::encode(selection)[..], "},\"declaration_line\":", value::quoted(if ok { unicode::truncate_utf8(line, 256) } else { "" })[..], "}"));
            }
            if children { symbols(results, children, path_name, text, name, depth + 1); }
        }
    }
}

fn location(results: Results&, item: json::Node?, workspace: const u8[:]) {
    let target = value::text(item, "uri");
    let link = if target.len == 0 { value::text(item, "targetUri") } else { target };
    var filename: u8[>..] = [];
    var absolute: u8[>..] = [];
    if !starts_with(link, "file:///") || !url::percent_decode(link[7..], filename) { results.truncated = true; return; }
    let first = if filename.len > 2 && filename[2] == ':' { 1 } else { 0 };
    if !tools::resolve(workspace, filename[first..], false, absolute) || absolute.len <= workspace.len || stat_kind(absolute, false) != 1 {
        results.truncated = true;
        return;
    }
    let span = json::member(item, if target.len == 0 { "targetSelectionRange" } else { "range" });
    var record = str("{\"path\":", value::quoted(absolute[workspace.len + 1..])[..], ",\"range\":", value::encode(span)[..]);
    var text: u8[>..] = [];
    if store::read_bounded(absolute, 1048576, text) && tools::valid_text(text) {
        let line, ok = line_at(text, value::number(json::member(span, "start"), "line", -1));
        if ok { format(record, ",\"declaration_line\":", value::quoted(unicode::truncate_utf8(line, 256))[..]); }
    }
    record.push('}');
    append_result(results, record);
}

// LocalCodeIntelligence allows 15 seconds for startup and a separate
// request timeout. A workspace scan keeps its existing shared deadline.
const LSP_QUERY_MS = 15000;

fn begin_query(peer: rpc::Peer&, single: bool) -> bool {
    let now = clock_ns();
    if !peer.lsp || now >= peer.deadline || sync::cancel_token_is_canceled(peer.token) { return false; }
    if single { peer.deadline = now + LSP_QUERY_MS * 1000000; }
    return true;
}

fn inspect(results: Results&, workspace: const u8[:], file: const u8[:], method: const u8[:], args: json::Node?,
           token: sync::CancelToken, timeout: i64, single: bool) -> bool {
    var text: u8[>..] = [];
    if file.len <= workspace.len || !store::read_bounded(file, 1048576, text) || !tools::valid_text(text) { return false; }
    let relative = file[workspace.len + 1..];
    var temp: u8[>..] = [];
    if !os::create_temp_dir("aster-code-query", temp) { return false; }
    defer { os::remove_dir_all(temp); }
    var peer = rpc::Peer { .. };
    if !launch(peer, workspace, file, text, temp, token, timeout) { rpc::close(peer); return false; }
    defer rpc::close(peer);
    var raw: u8[>..] = [];
    if !begin_query(peer, single) || !ask(peer, method, text, args, raw) { return false; }
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let items, err = json::parse(raw, nodes, buf);
    guard items else { return false; }
    if err.len != 0 { return false; }
    if method == "diagnostics" {
        if !value::is_array(items) { return false; }
        json::each(items) { item =>
            append_result(results, str("{\"location\":{\"path\":", value::quoted(relative)[..], ",\"range\":", value::encode(json::member(item, "range"))[..],
                "},\"severity\":\"", severity(value::number(item, "severity")), "\",\"code\":", value::encode(json::member(item, "code"))[..],
                ",\"source\":", value::encode(json::member(item, "source"))[..], ",\"message\":", value::quoted(value::text(item, "message"))[..], "}"));
        }
    } else if method == "documentSymbol" {
        if raw[..] != "null" && !value::is_array(items) { return false; }
        symbols(results, items, relative, text, "", 0);
    } else if value::is_array(items) {
        json::each(items) { item =>
            if results.count < results.limit { location(results, item, workspace); }
            else { results.truncated = true; }
        }
    } else if value::is_object(items) { location(results, items, workspace); }
    else if raw[..] != "null" { return false; }
    var updated: u8[>..] = [];
    if !store::read_bounded(file, 1048576, updated) || text[..] != updated[..] { return false; }
    results.scanned++;
    if single {
        let revision = max(0, stat_mtime(file, false));
        format(results.snapshot, "{\"revision\":", revision, ",\"stale\":false,\"content_hash\":\"");
        crypto::sha256_hex(text, results.snapshot);
        results.snapshot.append("\"}");
    }
    return results.body.len <= 1048576;
}

fn query(workspace: const u8[:], file: const u8[:], tool: const u8[:], args: json::Node?, token: sync::CancelToken, out: u8[>..]&) -> bool {
    let op = value::text(args, "operation");
    let method = operation(tool, op);
    let pattern = trim(value::text(args, "query"));
    let limit = value::number(args, "limit", 100);
    let searching = tool == "code_symbols" && op == "search";
    if method.len == 0 || limit < 1 || limit > 500 || (searching && (pattern.len == 0 || pattern.len > 512)) ||
       (!searching && method != "diagnostics" && file.len == 0) {
        out.append("Invalid code intelligence request");
        return false;
    }
    var results = Results { limit: limit, .. };
    if searching { results.query.append(permissions::lowercase(pattern)[..]); }
    if file.len > 0 {
        if !inspect(results, workspace, file, method, args, token, LSP_QUERY_MS, true) {
            out.append("Code intelligence unavailable. Check the language server, saved file and UTF-16 position.");
            return false;
        }
    } else {
        var walk = fs::WalkResult { .. };
        if !fs::walk_dir(workspace, 16, walk) { out.append("Unable to enumerate workspace"); return false; }
        let until = clock_ns() + 20000000000;
        var order: i64[>..] = [];
        for entry, i in walk.entries {
            if entry.kind == 1 && language(fs::walk_name(walk, i)).len != 0 { order.push(i); }
        }
        sort(order[..]) { a, b => compare(fs::walk_rel(walk, a), fs::walk_rel(walk, b)) < 0 }
        for i, n in order {
            if sync::cancel_token_is_canceled(token) { return false; }
            let remaining = (until - clock_ns()) / 1000000;
            if remaining < 1 || n >= 64 || results.count == limit || results.body.len >= 262144 { results.truncated = true; break; }
            var target: u8[>..] = [];
            if !tools::resolve(workspace, fs::walk_rel(walk, i), false, target) { continue; }
            var batch = Results { limit: limit - results.count, .. };
            batch.query.append(results.query[..]);
            if inspect(batch, workspace, target, method, args, token, min(remaining, 4000), false) {
                if batch.count > 0 && results.count > 0 { results.body.push(','); }
                results.body.append(batch.body[..]);
                results.count += batch.count;
                results.scanned++;
                if batch.truncated { results.truncated = true; }
            } else { results.truncated = true; }
        }
        if results.scanned == 0 { out.append("No supported saved source files or language servers available"); return false; }
        results.snapshot.append("null");
    }
    format(out, "{\"items\":[", results.body[..], "],\"truncated\":", results.truncated, ",\"workspace_revision\":", max(0, stat_mtime(workspace, false)),
        ",\"document\":", results.snapshot[..], ",\"files_scanned\":", results.scanned, "}");
    return !sync::cancel_token_is_canceled(token);
}
