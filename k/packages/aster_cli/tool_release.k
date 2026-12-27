// Resolve a provider selector once. HTTP responses are verified before a
// package can be unpacked, published, or selected by exec.
namespace toolrelease;
import std;
import os;
import json;
import crypto;
import base64;
import http.client;
import aster_http;
import aster_json;
import .tool_store;
import .tool_version;
import .tool_metadata;
import .tool_payload;
import .node_archive;
import .node_signature;
import .tool_activate;
import .update_command;

// Large distribution archives can take several minutes on low-bandwidth links.
const ARCHIVE_TIMEOUT_MS = 600000;

root struct Asset {
    name: u8[>..] = [],
    url: u8[>..] = [],
    integrity: u8[>..] = [],
    sibling: u8[>..] = [],
}

fn tokens(host: const u8[:], arch: const u8[:], musl: bool) -> const u8[:] {
    let arm = arch == "arm64" || arch == "aarch64";
    if !arm && arch != "amd64" && arch != "x86_64" { return ""; }
    if host == "darwin" {
        return if arm { "aarch64-apple-darwin darwin-aarch64 macos-arm64 macos_arm64 darwin-arm64 osx-arm64 mac_arm64" }
            else { "x86_64-apple-darwin darwin-x64 darwin-amd64 macos-x64 macos-amd64 macos_amd64 osx-x64 mac_x64" };
    }
    if host == "windows" {
        return if arm { "aarch64-pc-windows-msvc windows-arm64 windows_arm64" }
            else { "x86_64-pc-windows-msvc windows-x64 windows-amd64 windows_amd64" };
    }
    if host != "linux" { return ""; }
    if musl {
        return if arm { "aarch64-unknown-linux-musl linux-arm64-musl linux_arm64_musl linux-aarch64-musl" }
            else { "x86_64-unknown-linux-musl linux-x64-musl linux-amd64-musl linux_amd64_musl" };
    }
    return if arm { "aarch64-unknown-linux-gnu linux-arm64 linux_arm64 linux-aarch64 aarch64-unknown-linux-musl" }
        else { "x86_64-unknown-linux-gnu linux-x64 linux-amd64 linux_amd64 linux-x86_64 x86_64-unknown-linux-musl" };
}

fn score(name: const u8[:], tool: const u8[:], targets: const u8[:]) -> i64 {
    if name.len == 0 || targets.len == 0 || contains(name, '/') || contains(name, '\\') { return -1; }
    var key = str(name);
    to_lower(key[..]);
    if !ends_with(key, ".tar.gz") && !ends_with(key, ".tgz") && !ends_with(key, ".zip") && !ends_with(key, ".exe") &&
       contains(key, '.') { return -1; }
    if contains(tool, '-') && (!starts_with(key, tool) || key.len <= tool.len || !contains("-_.", key[tool.len])) { return -1; }
    var priority = 0;
    for token in split(targets, ' ') {
        if find(key, token) >= 0 {
            for variant in ["profile", "baseline", "musl", "android"] {
                if find(key, variant) >= 0 { return priority + 1; }
            }
            return priority;
        }
        priority += 2;
    }
    return -1;
}

fn github(asset: Asset&, raw: const u8[:], repo: const u8[:], tool: const u8[:], version: const u8[:],
          targets: const u8[:]) -> bool {
    var nodes: json::Node[>..] = [];
    var pool: u8[>..] = [];
    let doc, issue = json::parse(raw, nodes, pool);
    if issue.len > 0 { return false; }
    let tag = value::text(doc, "tag_name");
    let id = if starts_with(tag, "v") { tag[1..] } else { tag };
    var draft = false;
    if id != version || !toolmeta::flag(doc, "draft", draft) || draft { return false; }
    let entries = json::member(doc, "assets");
    if !value::is_array(entries) { return false; }
    guard entries else { return false; }
    var best = -1;
    var tied = false;
    var choice = Asset { .. };
    let prefix = str("https://github.com/", repo, "/releases/download/", tag, "/");
    json::each(entries) { item =>
        let name = value::text(item, "name");
        let rank = score(name, tool, targets);
        if rank >= 0 && (best < 0 || rank < best) {
            best = rank;
            tied = false;
            choice.name = str(name);
            choice.url = str(value::text(item, "browser_download_url"));
            choice.integrity = str(value::text(item, "digest"));
        } else if rank >= 0 && rank == best { tied = true; }
    }
    asset.name = str(choice.name[..]);
    asset.url = str(choice.url[..]);
    asset.integrity = str(choice.integrity[..]);
    if best < 0 || tied || asset.url[..] != str(prefix[..], asset.name[..])[..] { return false; }
    if asset.integrity.len > 0 {
        if starts_with(asset.integrity, "sha256:") {
            let hash = str(asset.integrity[7..]);
            asset.integrity = str(hash[..]);
        }
        to_lower(asset.integrity[..]);
        return pairupdate::hex_digest(asset.integrity);
    }
    json::each(entries) { item =>
        let name = value::text(item, "name");
        if name == str(asset.name[..], ".sha256")[..] || name == str(asset.name[..], ".sha256sum")[..] {
            let url = value::text(item, "browser_download_url");
            if url != str(prefix[..], name)[..] { return false; }
            choice.sibling = str(url);
        }
    }
    asset.sibling = str(choice.sibling[..]);
    return asset.sibling.len > 0;
}

fn npm(asset: Asset&, raw: const u8[:], package: const u8[:], version: const u8[:]) -> bool {
    var nodes: json::Node[>..] = [];
    var pool: u8[>..] = [];
    let doc, issue = json::parse(raw, nodes, pool);
    if issue.len > 0 || value::text(doc, "name") != package { return false; }
    let entry = json::member(json::member(doc, "versions"), version);
    if value::text(entry, "version") != version || value::text(entry, "name") != package { return false; }
    let dist = json::member(entry, "dist");
    let url = value::text(dist, "tarball");
    let integrity = value::text(dist, "integrity");
    if !starts_with(url, str("https://registry.npmjs.org/", package, "/-/")) || !ends_with(url, ".tgz") ||
       !starts_with(integrity, "sha512-") { return false; }
    let address = str(url);
    let expected = str(integrity[7..]);
    asset.url = str(address[..]);
    asset.integrity = str(expected[..]);
    return true;
}

fn sri(expected: const u8[:], raw: const u8[:]) -> bool {
    var digest: u8[>..] = [];
    let actual = crypto::sha512(raw);
    return base64::decode_strict(digest, expected) && digest[..] == actual[..];
}

fn get(url: const u8[:], limit: i64, data: u8[>..]&, timeout: i32 = 180000) -> i32 {
    var req = http::Request { timeout_ms: timeout, connect_timeout_ms: 10000, max_response_bytes: limit, .. };
    if url.len > req.url.cap { return 0; }
    req.url.append(url);
    req.headers.append("User-Agent: aster-cli\r\n");
    var response = http::Response { .. };
    var detail: u8[>..] = [];
    if !agent_http::request(req, response, detail) { return 0; }
    if response.status == 200 { data.append(response.body[..]); }
    return response.status as i32;
}

fn fetch(files: toolpayload::Files&, tool: const u8[:], version: const u8[:], identity: const u8[:]) -> bool {
    let kind, name, _ = split_once(toolstore::catalog(tool), ':');
    var asset = Asset { .. };
    var meta: u8[>..] = [];
    var raw: u8[>..] = [];
    if kind == "core" && name == "node" {
        var os_name: u8[>..] = [];
        var cpu: u8[>..] = [];
        if !host_os(os_name) || !host_arch(cpu) { return toolmeta::error("cannot identify Node target"); }
        let stem = nodearchive::stem(version, os_name, cpu, identity);
        if stem.len == 0 { return toolmeta::error("unsupported Node target"); }
        let windows = os_name[..] == "windows";
        let file = str(stem[..], if windows { ".zip" } else { ".tar.gz" });
        let origin = str("https://nodejs.org/dist/v", version, "/");
        var signature: u8[>..] = [];
        var expected: u8[>..] = [];
        if get(str(origin[..], "SHASUMS256.txt"), nodesig::LIMIT, meta) != 200 ||
           get(str(origin[..], "SHASUMS256.txt.sig"), nodesig::SIGNATURE_LIMIT, signature) != 200 ||
           !nodesig::verify(meta, signature) || !nodearchive::checksum(meta, file, expected) {
            return toolmeta::error("cannot verify Node release checksums");
        }
        if get(str(origin[..], file[..]), toolpayload::DOWNLOAD, raw, ARCHIVE_TIMEOUT_MS) != 200 {
            return toolmeta::error("cannot download Node distribution");
        }
        var actual: u8[>..] = [];
        crypto::sha256_hex(raw, actual);
        if actual[..] != expected[..] { return toolmeta::error("Node distribution checksum mismatch"); }
        return nodearchive::unpack(files, stem, raw, expected, windows) || toolmeta::error("invalid Node distribution");
    }
    if kind == "npm" {
        if get(toolmeta::endpoint(kind, name, 1), 33554432, meta) != 200 || !npm(asset, meta, name, version) {
            return toolmeta::error("invalid npm package metadata");
        }
        if get(asset.url, toolpayload::DOWNLOAD, raw, ARCHIVE_TIMEOUT_MS) != 200 { return toolmeta::error("cannot download npm package"); }
        if !sri(asset.integrity, raw) { return toolmeta::error("npm integrity mismatch"); }
        return toolpayload::npm(files, tool, raw) || toolmeta::error("cannot extract npm executable");
    }
    if kind != "github" && kind != "aqua" { return toolmeta::error(str("unsupported tool provider: ", kind)); }
    var host: u8[>..] = [];
    var arch: u8[>..] = [];
    if !host_os(host) || !host_arch(arch) { return toolmeta::error("unknown host platform"); }
    let targets = tokens(host, arch, ends_with(identity, "-musl"));
    let base = str("https://api.github.com/repos/", name, "/releases/tags/");
    var status = get(str(base[..], "v", version), 8388608, meta);
    if status == 404 { status = get(str(base[..], version), 8388608, meta); }
    if status != 200 { return toolmeta::error(str("cannot fetch release for ", tool, ": HTTP ", status)); }
    if !github(asset, meta, name, tool, version, targets) {
        return toolmeta::error(str("release has no unique checksummed host asset: ", tool, "@", version));
    }
    let current = pairupdate::Version { .. };
    if asset.sibling.len > 0 {
        var text: u8[>..] = [];
        if !pairupdate::fetch(asset.sibling, current, 65536, 30000, text) { return toolmeta::error("cannot fetch checksum"); }
        for c in trim(text) {
            if c == ' ' || c == '\t' || c == '\r' || c == '\n' { break; }
            asset.integrity.push(c);
        }
        if !pairupdate::hex_digest(asset.integrity) { return toolmeta::error("invalid SHA-256 checksum"); }
        to_lower(asset.integrity[..]);
    }
    if !pairupdate::fetch(asset.url, current, toolpayload::DOWNLOAD, ARCHIVE_TIMEOUT_MS, raw) {
        return toolmeta::error(str("cannot download ", asset.name[..]));
    }
    var sha: u8[>..] = [];
    crypto::sha256_hex(raw, sha);
    if sha[..] != asset.integrity[..] { return toolmeta::error("tool checksum mismatch"); }
    if ends_with(asset.name, ".zip") || ends_with(asset.name, ".tgz") || ends_with(asset.name, ".tar.gz") {
        if !toolpayload::archive(files, asset.name, raw) || toolpayload::program(files, tool) < 0 {
            return toolmeta::error(str("cannot extract executable from ", asset.name[..]));
        }
        return true;
    }
    return toolpayload::add(files, tool, raw, true);
}

fn ensure(root: const u8[:], name: const u8[:], version: const u8[:], identity: const u8[:], windows: bool,
          activate: bool = false) -> bool {
    if !toolstore::valid_version(version) { return toolmeta::error("invalid tool installation version"); }
    var row = toolstore::Receipt { .. };
    if toolstore::load(row, root, name, version) {
        return !activate || toolactivate::activate(root, name, version, windows);
    }
    var files = toolpayload::Files { .. };
    if !fetch(files, name, version, identity) { return false; }
    return toolpayload::publish(root, name, version, files, windows, activate) ||
        toolmeta::error(str("cannot publish tool: ", name, "@", version));
}

fn acquire(root: const u8[:], name: const u8[:], request: const u8[:], identity: const u8[:], windows: bool,
           row: toolstore::Receipt&, layout: toolstore::Layout&) -> bool {
    let spec = toolstore::catalog(name);
    if !toolmeta::refresh(root, name) { return false; }
    var listing = toolstore::Index { .. };
    if !toolstore::cache(root, spec, listing) || !listing.found { return toolmeta::error("version cache unavailable"); }
    var effective: u8[>..] = [];
    if !toolversion::effective(listing.releases, listing.aliases, request, effective) {
        return toolmeta::error(str("no version matches request: ", request));
    }
    let index = toolversion::select_version(listing.releases, effective);
    if index < 0 { return toolmeta::error(str("no version matches request: ", request)); }
    let version = listing.releases[index].id[..];
    if !ensure(root, name, version, identity, windows, true) { return false; }
    if !toolstore::load(row, root, name, version) || !toolstore::layout(root, row, layout) {
        return toolmeta::error(str("invalid tool installation: ", name));
    }
    return true;
}
