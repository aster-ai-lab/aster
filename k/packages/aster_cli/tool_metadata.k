// Provider metadata never executes package scripts. Publish a completed,
// validated listing as one file so a failed refresh leaves offline use intact.
namespace toolmeta;
import std;
import os;
import json;
import path;
import http.client;
import aster_http;
import aster_json;
import aster_core.store_files;
import aster_core.config_paths;
import .command_output;
import .tool_store;
import .tool_version;
import .env_command;

const MAX_RELEASES = 10000;
const MAX_LISTING = 8388608;

fn error(message: const u8[:]) -> bool {
    cmdout::fail(message);
    return false;
}

fn append(index: toolstore::Index&, id: const u8[:], unstable: bool) -> bool {
    if !toolstore::label(id) || index.releases.len >= MAX_RELEASES { return false; }
    var row = toolversion::Candidate { prerelease: unstable, .. };
    row.id = id;
    index.releases.push(row);
    return true;
}

fn alias(index: toolstore::Index&, key: const u8[:], target: const u8[:], lts: bool = false) -> bool {
    if !toolstore::label(key) || target.len > 1024 || !envcommand::version(target, 0) { return false; }
    if lts {
        for row in index.aliases {
            if row.key[..] == key { return row.target[..] == target; }
        }
    }
    if index.aliases.len >= MAX_RELEASES { return false; }
    var item = toolversion::Alias { .. };
    item.key = key;
    item.target = target;
    index.aliases.push(item);
    return true;
}

fn node(index: toolstore::Index&, document: json::Node?) -> bool {
    if !value::is_array(document) { return false; }
    var lts: u8[>..] = [];
    guard document else { return false; }
    json::each(document) { item =>
        let raw = value::text(item, "version");
        let id = if starts_with(raw, "v") { raw[1..] } else { raw };
        let major, _, numeric = split_once(id, '.');
        let _, number = parse_uint(major);
        if !numeric || !number || !toolstore::valid_version(id) ||
           !append(index, id, toolversion::prerelease(id)) { return false; }
        let marker = json::member(item, "lts");
        if marker {
            let flag, is_flag = json::as_bool(marker);
            if is_flag {
                if flag { return false; }
            } else {
                let line, ok = json::as_string(marker);
                if !ok || line.len == 0 { return false; }
                var slug = str(line);
                to_lower(slug[..]);
                if !alias(index, str("lts/", slug[..]), major, true) ||
                   !alias(index, str("lts-", slug[..]), major, true) { return false; }
                if lts.len == 0 || toolversion::order(lts, id) < 0 { lts = str(id); }
            }
        }
    }
    if lts.len == 0 { return true; }
    let latest, _, _ = split_once(lts, '.');
    return alias(index, "lts", latest) && alias(index, "lts/*", "lts");
}

fn npm(index: toolstore::Index&, document: json::Node?) -> bool {
    let versions = json::member(document, "versions");
    let tags = json::member(document, "dist-tags");
    if !value::is_object(versions) { return false; }
    guard versions else { return false; }
    json::each(versions) { entry =>
        if !append(index, entry.key, toolversion::prerelease(entry.key)) { return false; }
    }
    if tags {
        if !value::is_object(tags) { return false; }
        json::each(tags) { tag =>
            let id, ok = json::as_string(tag);
            if !ok || !alias(index, tag.key, id) { return false; }
        }
    }
    return true;
}

fn flag(item: json::Node?, key: const u8[:], field: bool&) -> bool {
    let entry = json::member(item, key);
    if !entry { return true; }
    let value, ok = json::as_bool(entry);
    field = value;
    return ok;
}

fn github(index: toolstore::Index&, document: json::Node?, more: bool&) -> bool {
    if !value::is_array(document) { return false; }
    guard document else { return false; }
    var count = 0;
    json::each(document) { item =>
        count++;
        var draft = false;
        var pre = false;
        if count > 100 || !flag(item, "draft", draft) { return false; }
        if !draft {
            let tag = value::text(item, "tag_name");
            let id = if starts_with(tag, "v") { tag[1..] } else { tag };
            if !flag(item, "prerelease", pre) || !append(index, id, pre) { return false; }
        }
    }
    more = count == 100;
    return true;
}

fn parse(index: toolstore::Index&, kind: const u8[:], raw: const u8[:], more: bool&) -> bool {
    var nodes: json::Node[>..] = [];
    var pool: u8[>..] = [];
    let doc, issue = json::parse(raw, nodes, pool);
    if issue.len > 0 { return false; }
    more = false;
    if kind == "npm" { return npm(index, doc); }
    if kind == "core" { return node(index, doc); }
    return github(index, doc, more);
}

fn endpoint(kind: const u8[:], name: const u8[:], page: i64) -> u8[>..] {
    if kind == "core" && name == "node" { return str("https://nodejs.org/dist/index.json"); }
    if kind == "github" || kind == "aqua" {
        return str("https://api.github.com/repos/", name, "/releases?per_page=100&page=", page);
    }
    if kind == "npm" {
        var url = str("https://registry.npmjs.org/");
        for c in name {
            if c == '/' { url.append("%2f"); }
            else { url.push(c); }
        }
        return url;
    }
    return str("");
}

fn publish(root: const u8[:], spec: const u8[:], index: toolstore::Index&) -> bool {
    if !toolstore::sort_listing(index) { return false; }
    var raw = str("{\"schema\":\"aster.use.tool-acquire.versions.v1\",\"spec\":", value::quoted(spec),
        ",\"listing\":{\"versions\":[");
    for row, i in index.releases {
        if i > 0 { raw.push(','); }
        format(raw, "{\"version\":", value::quoted(row.id), ",\"prerelease\":", row.prerelease, "}");
        if raw.len > MAX_LISTING { return false; }
    }
    raw.append("],\"aliases\":{");
    for row, i in index.aliases {
        if i > 0 { raw.push(','); }
        format(raw, value::quoted(row.key), ":", value::quoted(row.target));
        if raw.len > MAX_LISTING - 3 { return false; }
    }
    raw.append("}}}");
    let file = toolstore::cache_file(root, spec);
    return raw.len <= MAX_LISTING && store::private_dir(config::join_path(root, "cache")) &&
           store::private_dir(path::dir(file)) && store::write_private(file, raw);
}

fn refresh(root: const u8[:], tool: const u8[:]) -> bool {
    let spec = toolstore::catalog(tool);
    if spec.len == 0 { return error(str("unknown tool: ", tool)); }
    let kind, name, _ = split_once(spec, ':');
    var index = toolstore::Index { .. };
    for page in 1..102 {
        let url = endpoint(kind, name, page);
        if url.len == 0 { return error(str("version listing is not supported for ", spec)); }
        var query = http::Request { timeout_ms: 30000, connect_timeout_ms: 10000, max_response_bytes: 33554432, .. };
        query.url.append(url[..]);
        query.headers.append("User-Agent: aster-cli\r\nAccept: application/json\r\n");
        var response = http::Response { .. };
        var detail: u8[>..] = [];
        if !agent_http::request(query, response, detail) { return error(str("cannot fetch versions for ", spec)); }
        if response.status != 200 { return error(str("fetch versions for ", spec, ": HTTP ", response.status)); }
        var more = false;
        if !parse(index, kind, response.body, more) { return error(str("invalid version metadata for ", spec)); }
        if !more {
            if !publish(root, spec, index) { return error(str("cannot cache version metadata for ", spec)); }
            return true;
        }
    }
    return error("version metadata exceeds the release limit");
}
