// Desktop settings operate only on the selected host file. Source slices
// never leave this module, including on parse, concurrency or I/O errors.
namespace provider_file;
import std;
import os;
import path;
import json;
import crypto;
import text.unicode;
import http.client;
import aster_os;
import .acl;
import .config;
import .store;
import .value;
import .policy;

struct Range {
    start: i64 = 0,
    end: i64 = 0,
}

struct Block {
    raw: Range,
    name: Range,
    parent: i64 = -1,
}

root struct Document {
    names: u8[>..] = [],
    entries: Block[>..] = [],
    defaults: Block[>..] = [],
    error: i64 = 0,
}

fn label(doc: const Document&, item: const Block&) -> const u8[:] {
    return doc.names[item.name.start..item.name.end];
}

fn position(input: const acl::Scanner&, token: const acl::Token&) -> i64 {
    return input.at - token.raw.len;
}

fn balanced(source: const u8[:], doc: Document&) -> bool {
    var stack: i64[..64] = [];
    var input = acl::Scanner { source: source, .. };
    loop {
        let t = acl::next(input);
        doc.error = position(input, t);
        if t.tag == '!' { return false; }
        if t.tag == 0 { break; }
        if t.tag == '{' {
            if stack.len >= stack.cap { return false; }
            stack.push(doc.error);
        }
        if t.tag == '}' {
            if stack.len == 0 { return false; }
            stack.pop();
        }
    }
    if stack.len > 0 { doc.error = stack.pop(); return false; }
    return true;
}

fn scan(source: const u8[:], doc: Document&) -> bool {
    if !balanced(source, doc) { return false; }
    var input = acl::Scanner { source: source, .. };
    var parent: i64 = -1;
    loop {
        let field = acl::next(input);
        doc.error = position(input, field);
        if field.tag == 0 { return parent < 0; }
        if field.tag == ',' { continue; }
        if field.tag == '}' && parent >= 0 {
            doc.entries[parent].raw.end = input.at;
            parent = doc.entries[parent].parent;
            continue;
        }
        if field.tag != 'w' { return false; }
        let start = doc.error;
        var op = acl::next(input);
        if op.tag == '+' { op = acl::next(input); }
        doc.error = position(input, op);
        if op.tag == '=' {
            var from = input;
            let first = acl::next(from);
            var item: u8[>..] = [];
            if !acl::scalar(input, false, item) { doc.error = input.at; return false; }
            if parent < 0 && field.raw == "default_model" && first.tag == 's' {
                if doc.defaults.len >= 4096 { return false; }
                let name = Range { start: doc.names.len, end: doc.names.len + item.len };
                doc.names.append(item[..]);
                doc.defaults.push(Block { raw: Range { start: start, end: input.at }, name: name, .. });
            }
            continue;
        }
        var text: u8[>..] = [];
        var labels = 0;
        while op.tag == 's' {
            if !acl::string_value(op, text) { return false; }
            labels++;
            op = acl::next(input);
        }
        doc.error = position(input, op);
        if op.tag != '{' { return false; }
        let provider = parent < 0 && field.raw == "providers";
        let model = parent >= 0 && doc.entries[parent].parent < 0 && field.raw == "models";
        if labels != 1 || (!provider && !model) {
            if !acl::group(input, op.tag) { doc.error = input.at; return false; }
            continue;
        }
        if doc.entries.len >= 4608 || !config::clean(text) || text.len > 1024 { return false; }
        let name = Range { start: doc.names.len, end: doc.names.len + text.len };
        doc.names.append(text[..]);
        doc.entries.push(Block { raw: Range { start: start, .. }, name: name, parent: parent });
        parent = doc.entries.len - 1;
    }
}

fn syntax(pathname: const u8[:], source: const u8[:], offset: i64) -> u8[>..] {
    var line = 1;
    var column = 1;
    for c in source[..min(source.len, offset)] {
        if c == '\n' { line++; column = 1; }
        else if (c & 192) != 128 { column++; }
    }
    return str("{\"entries\":[],\"path\":", value::quoted(pathname)[..], ",\"line\":", line, ",\"column\":", column, "}");
}

fn digest(source: const u8[:]) -> u8[>..] {
    var bytes: u8[>..] = [];
    crypto::sha256_hex(source, bytes);
    return bytes;
}

fn add_id(out: u8[>..]&, id: const u8[:]) {
    if out.len > 0 { out.push(','); }
    json::format_string(out, id);
}

fn entries(doc: const Document&, cat: const config::Catalog&, valid: bool) -> u8[>..] {
    var out = str("[");
    var i = 0;
    while i < doc.entries.len {
        let parent = doc.entries[i];
        let name = label(doc, parent);
        let p = config::provider_number(cat, name);
        let invalid = p < 0 || cat.providers[p].invalid;
        var ids: u8[>..] = [];
        var missing: u8[>..] = [];
        var bad: u8[>..] = [];
        i++;
        while i < doc.entries.len && doc.entries[i].parent >= 0 {
            let model = label(doc, doc.entries[i]);
            add_id(ids, model);
            if valid && !invalid {
                let index = config::lookup(cat, str(name, "/", model));
                if index < 0 { add_id(bad, model); }
                else if name != "quark" && !config::configured(config::connection(cat.providers[p], cat.models[index])) {
                    add_id(missing, model);
                }
            }
            i++;
        }
        if out.len > 1 { out.push(','); }
        format(out, "{\"id\":", value::quoted(name)[..], ",\"models\":[", ids[..], "],\"invalid\":", valid && invalid,
            ",\"invalidModels\":[", bad[..], "],\"missing\":[", missing[..], "]}");
    }
    out.push(']');
    return out;
}

fn edit(source: const u8[:], doc: const Document&, provider: const u8[:], model: const u8[:], out: u8[>..]&) -> bool {
    var target = Range { .. };
    var preferred = Range { .. };
    if provider.len == 0 || contains(provider, '/') || !config::clean(provider) || !config::clean(model) { return false; }
    for item in doc.entries {
        let top = item.parent < 0;
        if top != (model.len == 0) { continue; }
        if top {
            if label(doc, item) != provider { continue; }
        } else if label(doc, doc.entries[item.parent]) != provider || label(doc, item) != model { continue; }
        if target.end > 0 { return false; }
        target = item.raw;
    }
    if target.end == 0 { return false; }
    for item in doc.defaults {
        let key, id, ok = split_once(label(doc, item), '/');
        if ok && key == provider && (model.len == 0 || model == id) {
            if preferred.end > 0 { return false; }
            preferred = item.raw;
        }
    }
    if !policy::acl_span(source.len, target.start, target.end, false) ||
       !policy::acl_span(source.len, preferred.start, preferred.end, true) { return false; }
    let order = policy::acl_edit_order(target.start, target.end, preferred.start, preferred.end);
    if order < 0 { return false; }
    let first = if order == 0 { preferred } else { target };
    let last = if order == 0 { target } else { preferred };
    out.append(source[..first.start]);
    out.append(source[first.end..last.start]);
    out.append(source[last.end..]);
    if out.len != policy::acl_kept(source.len, target.end - target.start, preferred.end - preferred.start) { return false; }
    if trim(out[..]).len == 0 { out.append("# Aster\n"); }
    var check = Document { .. };
    return scan(out, check);
}

fn replace_host_file(file: const u8[:], source: const u8[:], updated: const u8[:]) -> bool {
    let folder = path::dir(file);
    let pinned = filelock::pin_directory(folder);
    if pinned == 0 { return false; }
    defer filelock::release(pinned);
    let lock = config::join_path(folder, ".aster-acl-edit.lock");
    if !os_detail::make_dir_exclusive(lock) { return false; }
    defer { if filelock::matches_directory(pinned, folder) { delete_dir(lock); } }
    let temp = config::join_path(folder, str(".aster-config-", store::unique()[..], ".tmp"));
    if stat_kind(temp, false) != 0 || !filelock::matches_directory(pinned, folder) { return false; }
    defer { if filelock::matches_directory(pinned, folder) { delete_file(temp); } }
    if !store::write_private(temp, updated) || !sync_file(temp) { return false; }
    var current: u8[>..] = [];
    if !store::read_bounded(file, 1048576, current) || current[..] != source ||
       !filelock::matches_directory(pinned, folder) || stat_kind(file, false) != 1 { return false; }
    return rename_file(temp, file);
}

fn configured_path(explicit: const u8[:]) -> u8[>..] {
    if explicit.len > 0 { return str(explicit); }
    var envfile: u8[>..] = [];
    if env("ASTER_CONFIG", envfile) && envfile.len > 0 { return envfile; }
    let dir = config::home();
    if dir.len == 0 { return []; }
    return config::join_path(dir, ".aster/config.acl");
}

fn operation(explicit: const u8[:], request: const u8[:]) -> u8[>..] {
    let file = configured_path(explicit);
    if file.len == 0 || !config::clean(file) || request.len > 65536 { return []; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let params, err = json::parse(request, nodes, decoded);
    if err.len > 0 { return []; }
    let action = value::text(params, "action");
    let inspect = action == "inspect";
    if !inspect && action != "remove" { return []; }
    if !value::fields(params, if inspect { " action " } else { " action provider model revision " }) { return []; }
    if inspect && stat_kind(file, false) == 0 { return str("{\"entries\":[]}"); }
    var source: u8[>..] = [];
    if !store::read_bounded(file, 1048576, source) || !unicode::valid_utf8(source) { return []; }
    let hash = digest(source);
    var doc = Document { .. };
    if !scan(source, doc) {
        if inspect { return syntax(file, source, doc.error); }
        return [];
    }
    if inspect {
        var cat = config::Catalog { .. };
        let valid = config::parse(source, cat, true);
        return str("{\"path\":", value::quoted(file)[..], ",\"revision\":\"", hash[..], "\",\"entries\":",
            entries(doc, cat, valid)[..], ",\"invalid\":", !valid, "}");
    }
    let model = value::text(params, "model");
    let field = json::member(params, "model");
    if field && model.len == 0 && value::encode(field)[..] != "null" { return []; }
    if value::text(params, "revision") != hash[..] { return []; }
    var output: u8[>..] = [];
    if !edit(source, doc, value::text(params, "provider"), model, output) ||
        !replace_host_file(file, source, output) { return []; }
    return str("{\"entries\":[]}");
}

fn public_url(raw: const u8[:]) -> bool {
    if raw.len == 0 { return true; }
    for c in raw { if contains("?#@\\", c) || c <= 32 || c == 127 { return false; } }
    var target = http::ParsedUrl { .. };
    return http::parse_url(raw, target) && target.host.len > 0;
}

fn settings(cat: const config::Catalog&, index: i64) -> u8[>..] {
    let p = cat.providers[index];
    let protocol = config::protocol_of(p);
    if p.invalid || protocol.len == 0 || p.quark_account || protocol == "cursor" || protocol == "codex" || !public_url(p.url) { return []; }
    var endpoint = str(p.url[..]);
    for _ in p.trailing_slashes { endpoint.push('/'); }
    var ids: u8[>..] = [];
    for model in cat.models {
        if model.provider == index && !model.invalid { add_id(ids, model.id); }
    }
    let header = if p.session_header.len > 0 { value::quoted(p.session_header) } else { str("null") };
    return str("{\"id\":", value::quoted(p.id)[..], ",\"protocol\":", value::quoted(protocol)[..],
        ",\"endpoint\":", value::quoted(endpoint)[..], ",\"hasKey\":", p.key.len > 0 && p.key[..] != "替换为你的密钥",
        ",\"hasHeaders\":", p.headers.len > 0, ",\"sessionHeader\":", header[..], ",\"models\":[", ids[..], "]}");
}
