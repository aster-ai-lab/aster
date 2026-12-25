// All redirects, probes and byte ranges go through the same public-address
// validation and pinned connection path as web_fetch. Each worker owns its
// own file. Only the caller can publish a completed, verified artifact.
namespace download;
import std;
import aster_http;
import os;
import time;
import crypto;
import hex;
import http.client;
import sync;
import channel;
import .fetch;
import .resolve;
import .markup;
import .download_path;

const MAX_SIZE = 8589934592;

struct Options {
    limit: i64 = 536870912,
    connections: i64 = 0,
    deadline: i64,
    token: sync::CancelToken,
}

struct Receipt {
    size: i64 = 0,
    connections: i64 = 1,
    ranged: bool = false,
    name: u8[..240] = "",
    content_type: u8[..256] = "",
    digest: u8[..64] = "",
}

struct Part {
    start: i64,
    end: i64,
    total: i64,
}

fn count(total: i64, requested: i64) -> i64 {
    let size = max(0, total);
    let adaptive = if size < 2359296 { 1 } else if size < 6553600 { 2 } else if size < 12845056 { 3 } else { 4 };
    return clamp(if requested <= 0 { adaptive } else { requested }, 1, min(4, max(1, size / 2097152)));
}

fn range_for(total: i64, workers: i64, index: i64) -> Part {
    let n = (total + workers - 1) / workers;
    let chunk = ((n + 4095) / 4096) * 4096;
    return Part { start: index * chunk, end: min(total, (index + 1) * chunk) - 1, total: total };
}

fn content_range(text: const u8[:]) -> Part {
    let bad = Part { start: -1, end: -1, total: -1 };
    if !starts_with(text, "bytes ") { return bad; }
    let left, right, slash = split_once(text[6..], '/');
    let total, valid = parse_int(right);
    if !slash || !valid || total < 0 || total > MAX_SIZE { return bad; }
    if left == "*" { return Part { start: -1, end: -1, total: total }; }
    let a, b, dash = split_once(left, '-');
    let first, ok1 = parse_int(a);
    let last, ok2 = parse_int(b);
    if !dash || !ok1 || !ok2 || first < 0 || last < first || last >= total { return bad; }
    return Part { start: first, end: last, total: total };
}

fn validator(headers: const u8[:]) -> const u8[:] {
    let etag = header(headers, "etag");
    if etag.len > 1 && starts_with(etag, "\"") && ends_with(etag, "\"") { return etag; }
    return header(headers, "last-modified");
}

fn connect(address: u8[>..]&, options: Options, part: Part, guard_tag: const u8[:],
           stream: agent_http::Stream&, headers: u8[>..]&) -> bool {
    if guard_tag.len > 512 || contains(guard_tag, '\r') || contains(guard_tag, '\n') || contains(guard_tag, 0) { return false; }
    for hop in 6 {
        let remaining = http::remaining_ms(options.deadline, 3600000);
        if remaining < 1 || sync::cancel_token_is_canceled(options.token) || !web::public_url(address) { return false; }
        var req = http::Request { connect_timeout_ms: min(10000, remaining), timeout_ms: remaining, max_response_bytes: options.limit, .. };
        req.url.append(address[..]);
        req.headers.append("Accept: */*\r\nAccept-Encoding: identity\r\nUser-Agent: AsterCode/9.5 (workspace download)\r\n");
        if part.start >= 0 { format(req.headers, "Range: bytes=", part.start, "-", part.end, "\r\n"); }
        if guard_tag.len > 0 { format(req.headers, "If-Range: ", guard_tag, "\r\n"); }
        if !web::start_with_headers(req, options.token, stream, headers) { return false; }
        let status = agent_http::stream_status(stream);
        if status != 301 && status != 302 && status != 303 && status != 307 && status != 308 {
            let coding = header(headers, "content-encoding");
            return (coding.len == 0 || web::lower(coding)[..] == "identity") &&
                !(stream.chunked && stream.content_length >= 0);
        }
        if hop >= 5 || guard_tag.len > 0 { return false; }
        let location = header(headers, "location");
        var prev = http::ParsedUrl { .. };
        var next: u8[>..] = [];
        if location.len == 0 || !http::parse_url(address, prev) || !http::resolve_redirect_url(prev, location, next) ||
            !web::public_url(next) || (prev.is_https && !starts_with(next[..], "https://")) { return false; }
        address.clear();
        address.append(next[..]);
        agent_http::stream_close(stream);
        agent_http::reset_stream(stream);
        headers.clear();
    }
    return false;
}

fn transfer(options: Options, stream: agent_http::Stream&, file: const u8[:], expected: i64) -> i64 {
    let limit = if expected < 0 { options.limit } else { min(expected, options.limit) };
    if stream.content_length > limit || (expected >= 0 && stream.content_length >= 0 && stream.content_length != expected) ||
        !write_file(file, "") || !chmod(file, 384) { return -1; }
    var buf: u8[65536] = [0; 65536];
    var size = 0;
    loop {
        let left = http::remaining_ms(options.deadline, 30000);
        if left < 1 || sync::cancel_token_is_canceled(options.token) { return -1; }
        let n = agent_http::stream_read(stream, buf[..], left);
        if n == 0 { break; }
        if n < 0 || n > limit - size || !append_file(file, buf[..n]) { return -1; }
        size += n;
    }
    if (expected >= 0 && expected != size) || (stream.content_length >= 0 && stream.content_length != size) { return -1; }
    return size;
}

fn copy_bytes(file: const u8[:], destination: const u8[:], options: Options, state: crypto::Sha256&) -> i64 {
    let reader = os_reader::open(file);
    if reader == 0 { return -1; }
    defer os_reader::close(reader);
    var data: u8[>..] = [];
    var total = 0;
    loop {
        if time::monotonic_ns() >= options.deadline || sync::cancel_token_is_canceled(options.token) { return -1; }
        data.clear();
        let n = os_reader::read(reader, data, 262144);
        if n == 0 { break; }
        if n < 0 || n != data.len || n > options.limit - total { return -1; }
        crypto::sha256_update(state, data);
        if destination.len > 0 && !append_file(destination, data) { return -1; }
        total += data.len;
    }
    return total;
}

fn range_get(options: Options, target: const u8[:], file: const u8[:], tag: const u8[:], part: Part) -> bool {
    var address = str(target);
    var stream = agent_http::Stream { .. };
    var headers: u8[>..] = [];
    defer agent_http::stream_close(stream);
    if !connect(address, options, part, tag, stream, headers) || stream.status != 206 || validator(headers) != tag { return false; }
    let returned = content_range(header(headers, "content-range"));
    if returned.start != part.start || returned.end != part.end || returned.total != part.total { return false; }
    let expected = part.end - part.start + 1;
    return transfer(options, stream, file, expected) == expected;
}

thread_fn range_worker(options: Options, target: u8[], file: u8[], tag: u8[], part: Part, mailbox: channel::Channel<bool>) {
    channel::try_send(mailbox, range_get(options, target, file, tag, part));
}

fn parallel(options: Options, address: const u8[:], file: const u8[:], tag: const u8[:], total: i64, n: i64, sha: crypto::Sha256&) -> bool {
    let mailbox = channel::open<bool>(n);
    defer channel::release(mailbox);
    var workers: i64[..4] = [];
    for i in n {
        let path = str(file, ".", i);
        workers.push(thread_spawn(range_worker, options, address, path[..], tag, range_for(total, n, i), mailbox));
    }
    var ok = true;
    for thread in workers {
        thread_wait(thread);
        let result, code = channel::try_recv(mailbox);
        if code != 1 || !result { ok = false; }
    }
    if !ok || !write_file(file, "") || !chmod(file, 384) { return false; }
    for i in n {
        let part = range_for(total, n, i);
        let path = str(file, ".", i);
        if copy_bytes(path, file, options, sha) != part.end - part.start + 1 { return false; }
        delete_file(path);
    }
    return true;
}

fn obtain(options: Options, source: const u8[:], file: const u8[:], receipt: Receipt&, message: u8[>..]&) -> bool {
    if options.limit < 1 || options.limit > MAX_SIZE || options.connections < 0 || options.connections > 4 { return false; }
    var address = str(source);
    var stream = agent_http::Stream { .. };
    var headers: u8[>..] = [];
    defer agent_http::stream_close(stream);
    let probe = Part { start: 0, end: 0, total: 0 };
    if !connect(address, options, probe, "", stream, headers) { message.append("Download unavailable or unsafe destination"); return false; }
    let status = agent_http::stream_status(stream);
    let selected = content_range(header(headers, "content-range"));
    if status != 200 && status != 206 && !(status == 416 && selected.total == 0) {
        format(message, "Download HTTP status ", status);
        return false;
    }
    var url = http::ParsedUrl { .. };
    if !http::parse_url(address, url) { return false; }
    receipt.name.append(filename(header(headers, "content-disposition"), url.path)[..]);
    let media = header(headers, "content-type");
    if media.len <= receipt.content_type.cap {
        var ascii = true;
        for c in media { if c < 32 || c > 126 { ascii = false; } }
        if ascii { receipt.content_type.append(media); }
    }
    let total = if status == 200 { stream.content_length } else { selected.total };
    if total > options.limit { message.append("Download exceeds max_bytes"); return false; }
    if status == 206 && (selected.start != 0 || selected.end != 0 || total <= 0) {
        message.append("Invalid Content-Range on download probe");
        return false;
    }
    receipt.ranged = status == 206;
    let tag = str(validator(headers));
    let n = if receipt.ranged && tag.len > 0 { count(total, options.connections) } else { 1 };
    var sha = crypto::sha256_init();
    if status != 200 { agent_http::stream_close(stream); agent_http::reset_stream(stream); }
    if n > 1 {
        if !parallel(options, address, file, tag, total, n, sha) {
            message.append("Range download failed, representation changed or incomplete");
            return false;
        }
        receipt.connections = n;
        receipt.size = total;
    } else {
        if status != 200 {
            var full_headers: u8[>..] = [];
            let all = Part { start: -1, end: -1, total: total };
            // No probe bytes enter the file. A full representation need not
            // repeat a range validator. Its length and requested SHA still
            // have to match. Parallel parts always require the same tag.
            if !connect(address, options, all, "", stream, full_headers) || stream.status != 200 {
                message.append("Cannot retrieve the full representation");
                return false;
            }
        }
        let bytes = transfer(options, stream, file, total);
        if bytes < 0 || copy_bytes(file, "", options, sha) != bytes {
            message.append("Download incomplete, cancelled or exceeds limit");
            return false;
        }
        receipt.size = bytes;
    }
    var digest: u8[>..] = [];
    let hash = crypto::sha256_final(sha);
    hex::encode(digest, hash[..]);
    receipt.digest.append(digest[..]);
    return sync_file(file);
}
