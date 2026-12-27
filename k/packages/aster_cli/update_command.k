// Aster updates name the CLI and ACP as a single release. Checks only read
// the channel and confirm that the selected asset exists for local releases.
namespace pairupdate;
import std;
import os;
import json;
import http.client;
import sync;
import time;
import .update_progress;
import aster_http;
import aster_core.config_paths;
import aster_core.store_files;
import aster_json;
import .options;
import .update_install;
import .command_help;

const OFFICIAL = "https://github.com/aster-ai-lab/aster/releases/download/";
const MANIFEST_LIMIT = 65536;
const REFUSE = "this updater does not download that binary";
const MANIFEST_READ = "cannot read the channel manifest";
const USAGE = "aster update [OPTIONS]";

struct Version {
    numbers: i64[3] = [0; 3],
}

root struct Request {
    check: bool = false,
    machine: bool = false,
    force: bool = false,
    background: bool = false,
    trigger: u8[>..] = [],
    requested: u8[>..] = [],
}

root struct Release {
    version: Version = Version { .. },
    tag: u8[..48] = "",
    asset: u8[..96] = "",
    digest: u8[..64] = "",
    source: u8[>..] = [],
    local: bool = false,
}

fn problem(message: const u8[:]) -> i32 {
    return updatebar::fail(message);
}

fn version(text: const u8[:], result: Version&) -> bool {
    var count = 0;
    for part in split(text, '.') {
        if count >= 3 || part.len == 0 { return false; }
        var number = 0;
        for c in part {
            if c < '0' || c > '9' { return false; }
            number = number * 10 + (c - '0');
            if number > 4294967295 { return false; }
        }
        result.numbers[count] = number;
        count++;
    }
    return count == 3 && text.len > 0 && text[text.len - 1] != '.';
}

fn display(v: Version) -> u8[>..] {
    return str(v.numbers[0], ".", v.numbers[1], ".", v.numbers[2]);
}

fn newer(candidate: Version, current: Version) -> bool {
    for i in 3 {
        if candidate.numbers[i] != current.numbers[i] { return candidate.numbers[i] > current.numbers[i]; }
    }
    return false;
}

fn platform(identity: const u8[:]) -> const u8[:] {
    var host: u8[>..] = [];
    var arch: u8[>..] = [];
    if !host_os(host) || !host_arch(arch) { return "unsupported"; }
    if host[..] == "darwin" { return "macos"; }
    if host[..] == "windows" { return "windows"; }
    if host[..] != "linux" { return "unsupported"; }
    let musl = ends_with(identity, "-musl");
    if arch[..] == "arm64" { return if musl { "linux-musl-arm64" } else { "linux-arm64" }; }
    if arch[..] == "amd64" { return if musl { "linux-musl" } else { "linux" }; }
    return "unsupported";
}

fn hex_digest(text: const u8[:]) -> bool {
    if text.len != 64 { return false; }
    for c in text {
        if (c < '0' || c > '9') && (c < 'A' || c > 'F') && (c < 'a' || c > 'f') { return false; }
    }
    return true;
}

fn manifest(channel: Release&, data: const u8[:], target: const u8[:], requested: const u8[:]) -> i32 {
    if data.len > MANIFEST_LIMIT { return problem("channel manifest is too large"); }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let root, error = json::parse(data, nodes, strings);
    if error.len > 0 { return problem("channel manifest is not JSON"); }
    if !value::is_object(root) { return problem("channel manifest is not an object"); }
    if !version(value::text(root, "version"), channel.version) {
        return problem("channel manifest has no release version");
    }
    let tag, valid = json::as_string(json::member(root, "tag"));
    if !valid { return problem("channel manifest has no tag"); }
    let number = display(channel.version);
    let expected = str("aster-cli-v", number[..]);
    if tag != expected[..] { return problem("channel manifest tag does not match its version"); }
    if !channel.local && requested.len > 0 && number[..] != requested {
        return problem("channel manifest tag does not match the requested release");
    }
    channel.tag.append(tag);
    let entries = json::member(root, "assets");
    if !value::is_object(entries) { return problem("channel manifest has no assets"); }
    var found = false;
    for os_name in ["linux", "linux-arm64", "linux-musl", "linux-musl-arm64", "macos", "windows"] {
        let entry = json::member(entries, os_name);
        if !entry { continue; }
        if !value::is_object(entry) { return problem(str("channel manifest asset ", os_name, " is not an object")); }
        let expected_name = str(tag, "-", os_name, if os_name == "windows" { ".zip" } else { ".tar.gz" });
        let digest = value::text(entry, "sha256");
        if value::text(entry, "name") != expected_name[..] || !hex_digest(digest) {
            return problem(str("channel manifest asset ", os_name, " is malformed"));
        }
        found = true;
        if os_name == target {
            channel.asset.append(expected_name[..]);
            channel.digest.append(digest);
            to_lower(channel.digest[..]);
        }
    }
    if !found { return problem("channel manifest has no assets"); }
    if requested.len > 0 && number[..] != requested {
        return problem(str("release ", tag, " does not match the requested version ", requested));
    }
    if channel.asset.len == 0 {
        return problem(str("channel manifest has no ", tag, "-", target, if target == "windows" { ".zip" } else { ".tar.gz" }));
    }
    return 0;
}

fn allowed_host(url: const http::ParsedUrl&) -> bool {
    if !url.is_https { return false; }
    let name = url.host[..];
    return http::eq_ci(name, "github.com") || http::eq_ci(name, "release-assets.githubusercontent.com") ||
        http::eq_ci(name, "objects.githubusercontent.com") || http::eq_ci(name, "github-releases.githubusercontent.com");
}

fn fetch(url: const u8[:], current: Version, limit: i64, timeout: i32, out: u8[>..]&, progress: bool = false) -> bool {
    var query = http::Request { timeout_ms: timeout, connect_timeout_ms: timeout, max_response_bytes: limit, .. };
    if url.len > query.url.cap { return false; }
    query.url.append(url);
    format(query.headers, "User-Agent: aster-cli/", display(current)[..], "\r\n");
    let deadline = time::monotonic_ns() + (timeout as i64) * 1000000;
    for _ in 5 {
        var parsed = http::ParsedUrl { .. };
        if !http::parse_url(query.url, parsed) || !allowed_host(parsed) { return false; }
        var stream = agent_http::Stream { .. };
        defer agent_http::stream_close(stream);
        var raw: u8[>..] = [];
        query.timeout_ms = http::remaining_ms(deadline, timeout);
        if query.timeout_ms < 1 { return false; }
        let status = agent_http::open_request(query, sync::cancel_token_none(), stream, raw);
        if status >= 200 && status < 300 {
            let total = stream.content_length;
            if total > limit { return false; }
            if progress { updatebar::push(0, total); }
            var chunk: u8[4096] = [0; 4096];
            loop {
                let left = http::remaining_ms(deadline, timeout);
                if left < 1 { return false; }
                let n = agent_http::stream_read(stream, chunk[..], left);
                if n == 0 { return total < 0 || out.len == total; }
                if n < 0 || n > limit - out.len { return false; }
                out.append(chunk[..n]);
                if progress { updatebar::push(out.len, total); }
            }
        }
        if status != 301 && status != 302 && status != 303 && status != 307 && status != 308 { return false; }
        var response = http::ParsedHeaders { .. };
        if !http::parse_response_headers(raw, response) { return false; }
        var next: u8[>..] = [];
        if response.location.len == 0 || !http::resolve_redirect_url(parsed, response.location, next) ||
           next.len > query.url.cap { return false; }
        query.url.clear();
        query.url.append(next[..]);
    }
    return false;
}

fn local_archive(file: const u8[:], out: u8[>..]&) -> i32 {
    let info, valid = os::lstat(file);
    if !valid || info.kind != 1 || info.size < 0 { return problem("release archive is missing"); }
    if info.size > pairinstall::MAX_ARCHIVE { return problem("release archive is too large"); }
    let fd = os_reader::open(file);
    if fd == 0 { return problem("release archive is missing"); }
    defer os_reader::close(fd);
    updatebar::push(0, info.size);
    loop {
        let n = os_reader::read(fd, out, min(4096, pairinstall::MAX_ARCHIVE + 1 - out.len));
        if n < 0 { return problem("cannot read the local release archive"); }
        if n == 0 { return 0; }
        if out.len > pairinstall::MAX_ARCHIVE { return problem("release archive is too large"); }
        updatebar::push(out.len, info.size);
    }
}

fn resolve(channel: Release&, current: Version, target: const u8[:], requested: const u8[:]) -> i32 {
    var base: u8[>..] = [];
    var data: u8[>..] = [];
    channel.local = env("ASTER_RELEASE_BASE", base);
    if channel.local {
        if find(base, "://") >= 0 { return problem(REFUSE); }
        if stat_kind(base, true) != 2 { return problem("ASTER_RELEASE_BASE is not a local release directory"); }
        let file = config::join_path(base, "latest.json");
        let bytes = stat_size(file, false);
        if bytes > MANIFEST_LIMIT { return problem("channel manifest is too large"); }
        if bytes < 0 { return problem(str("cannot read ", file[..], ": No such file or directory (os error 2)")); }
        if !store::read_bounded(file, MANIFEST_LIMIT, data) { return problem(MANIFEST_READ); }
    } else {
        let tag = if requested.len == 0 { str("aster-cli-stable") } else { str("aster-cli-v", requested) };
        if !fetch(str(OFFICIAL, tag[..], "/latest.json"), current, MANIFEST_LIMIT + 1, 30000, data) {
            return problem(MANIFEST_READ);
        }
    }
    let code = manifest(channel, data, target, requested);
    if code != 0 { return code; }
    if channel.local {
        channel.source = config::join_path(base, channel.asset);
        if stat_kind(channel.source, true) != 1 { return problem(str("local release is missing ", channel.asset[..])); }
    } else { format(channel.source, OFFICIAL, channel.tag[..], "/", channel.asset[..]); }
    return 0;
}

fn parse(request: Request&, start: i32) -> i32 {
    var global = cli::Global { .. };
    var index = start as i64;
    var flags: u8[>..] = [];
    while index < arg_count() {
        var input: u8[>..] = [];
        arg(index, input);
        index++;
        if input[..] == "--help" || input[..] == "-h" { return clihelp::path("update"); }
        let status = cli::global_option(global, input, index, USAGE, true);
        if status > 0 { return status; }
        if status == 0 { continue; }
        let equal = find(input, "=");
        let key = if equal > 0 { input[..equal] } else { input[..] };
        let takes = key == "--version" || key == "--trigger";
        if key != "--check" && key != "--json" && key != "--auto" && key != "--force-reinstall" &&
           key != "--alpha" && key != "--stable" && key != "--enterprise" && !takes {
            return cli::argument_error(str("unexpected argument '", key, "' found"), USAGE);
        }
        let label = if key == "--version" { "--version <VERSION>" } else if key == "--trigger" {
            "--trigger <TRIGGER>" } else { key };
        if find(flags, str(key, " ")) >= 0 { return cli::argument_error(str("the argument '", label, "' cannot be used multiple times"), USAGE); }
        format(flags, key, " ");
        if takes {
            var value: u8[>..] = [];
            if equal >= 0 { value.append(input[equal+1..]); }
            else if index < arg_count() { arg(index, value); index++; }
            if value.len == 0 || (equal < 0 && value[0] == '-') { return cli::missing(label); }
            if key == "--version" { request.requested.append(value[..]); }
            else { request.trigger.append(value[..]); }
        } else if equal >= 0 {
            return cli::argument_error(str("unexpected value '", input[equal+1..], "' for '", key,
                "' found; no more were expected"), str("aster update ", key));
        } else if key == "--alpha" || key == "--enterprise" {
            return problem("Aster CLI updates require the stable channel");
        } else if key == "--check" { request.check = true; }
        else if key == "--json" { request.machine = true; }
        else if key == "--auto" { request.background = true; }
        else if key == "--force-reinstall" { request.force = true; }
    }
    if request.trigger[..] == "user_command" { request.background = false; }
    else if request.trigger[..] == "auto_background" || request.trigger[..] == "leader_converge" { request.background = true; }
    return -1;
}

fn run(start: i32, identity: const u8[:], build: const u8[:]) -> i32 {
    var request = Request { .. };
    let code = parse(request, start);
    if code >= 0 { return code; }
    if request.background && !request.check && !request.machine { return problem("Aster does not apply background updates"); }
    var current = Version { .. };
    let sep = find(build, " ");
    if !version(if sep >= 0 { build[..sep] } else { build }, current) { return problem("Invalid Aster release version"); }
    var requested: u8[>..] = [];
    if request.requested.len > 0 {
        let name = request.requested[..];
        let offset = if starts_with(name, "aster-cli-v") { 11 } else if name[0] == 'v' { 1 } else { 0 };
        var desired = Version { .. };
        if !version(name[offset..], desired) { return problem("--version wants a release triple such as 0.1.2"); }
        requested = display(desired);
    }
    var base: u8[>..] = [];
    if env("ASTER_INSTALL_URL", base) || env("GROK_INSTALL_URL", base) { return problem(REFUSE); }
    if !request.check && !request.machine { updatebar::begin(); }
    var channel = Release { .. };
    let status = resolve(channel, current, platform(identity), requested);
    if status != 0 { return status; }
    let latest = display(channel.version);
    let available = newer(channel.version, current);
    if request.machine {
        print("{\"currentVersion\":", value::quoted(build)[..], ",\"latestVersion\":\"", latest[..],
            "\",\"updateAvailable\":", available, ",\"installer\":\"aster-cli\",\"channel\":\"unknown\",\"autoUpdate\":false,\"error\":null}");
    } else if request.check {
        print("release=", channel.tag[..], "\nlatest=", latest[..], "\nupdateAvailable=", available, "\nautoUpdate=false");
    } else if requested.len == 0 && !request.force && !available {
        updatebar::finish();
        print("Aster CLI pair is current\nrelease=", channel.tag[..], "\nlatest=", latest[..]);
    } else {
        updatebar::finish();
        write_stderr(str("Updating Aster ", display(current)[..], " -> ", latest[..], "\n"));
        updatebar::show("Downloading...");
        var archive: u8[>..] = [];
        if channel.local {
            let result = local_archive(channel.source, archive);
            if result != 0 { return result; }
        } else if !fetch(channel.source, current, pairinstall::MAX_ARCHIVE, 300000, archive, true) {
            return problem("cannot download the Aster CLI release");
        }
        return pairinstall::install(archive, channel.digest, identity, latest, platform(identity) == "windows", request.force);
    }
    return 0;
}
