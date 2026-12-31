// Parse once at the host boundary. Both trust records and conflict detection
// use sorted names and include the entire transport, arguments and overrides.
namespace connector;
import std;
import http.client;
import json;
import .value;
import .acl;

struct Pair {
    key: u8[..128] = "",
    val: u8[..8192] = "",
}

fn identifier(name: const u8[:]) -> bool {
    if name.len == 0 || name.len > 128 || find(name, "__") >= 0 { return false; }
    for ch in name { if !ascii::is_alnum(ch) && !contains("_.-", ch) { return false; } }
    return true;
}

fn target(url: const u8[:]) -> bool {
    var endpoint = http::ParsedUrl { .. };
    return url.len > 0 && url.len <= 2048 && !contains(url, '#') && !contains(url, '\\') && http::parse_url(url, endpoint);
}

fn add_pair(items: Pair[>..]&, name: const u8[:], val: const u8[:], headers: bool) -> bool {
    if items.len >= 64 || name.len == 0 || name.len > 128 || val.len > 8192 || contains(val, 0) { return false; }
    if headers {
        for ch in name { if !ascii::is_alnum(ch) && !contains("-_", ch) { return false; } }
        for ch in val { if ch < 32 || ch == 127 { return false; } }
        for forbidden in ["Host", "Connection", "Upgrade", "Transfer-Encoding", "Content-Length", "Content-Type", "Accept",
                          "Proxy-Authorization", "Mcp-Session-Id", "MCP-Protocol-Version", "Expect", "Trailer", "TE"] {
            if http::eq_ci(name, forbidden) { return false; }
        }
    } else {
        if ascii::is_digit(name[0]) { return false; }
        for ch in name { if !ascii::is_alnum(ch) && ch != '_' { return false; } }
    }
    for prev in items { if http::eq_ci(prev.key, name) { return false; } }
    var entry = Pair { .. };
    entry.val.append(val);
    entry.key.append(name);
    items.push(entry);
    return true;
}

fn emit_pairs(items: Pair[>..]&, attributes: u8[>..]&, raw: u8[>..]&, headers: bool) -> bool {
    var order: i64[>..] = [];
    for i in items.len { order.push(i); }
    sort(order[..]) { a, b => compare(items[a].key, items[b].key) < 0 }
    attributes.push('{');
    for pos, i in order {
        let item: const Pair& = items[pos];
        if i > 0 { attributes.push(','); }
        json::format_key(attributes, item.key);
        json::format_string(attributes, item.val);
        if headers { format(raw, item.key[..], ": ", item.val[..], "\r\n"); }
        else { format(raw, item.key[..], "=", item.val[..], "\0"); }
        if attributes.len > 65535 || raw.len > 65535 { return false; }
    }
    attributes.push('}');
    return true;
}

fn acl_pairs(input: acl::Scanner&, trusted: bool, attributes: u8[>..]&, raw: u8[>..]&, headers: bool) -> bool {
    if acl::next(input).tag != '{' { return false; }
    var items: Pair[>..] = [];
    loop {
        let field = acl::next(input);
        if field.tag == '}' { break; }
        if field.tag == ',' { continue; }
        var name: u8[>..] = [];
        if !acl::string_value(field, name) { return false; }
        let op = acl::next(input);
        if op.tag != '=' && op.tag != ':' { return false; }
        var val: u8[>..] = [];
        if !acl::scalar(input, trusted, val) || !add_pair(items, name, val, headers) { return false; }
    }
    return emit_pairs(items, attributes, raw, headers);
}

fn client_pairs(entries: json::Node?, attributes: u8[>..]&, raw: u8[>..]&, headers: bool) -> bool {
    var items: Pair[>..] = [];
    if entries {
        if !value::is_array(entries) { return false; }
        json::each(entries) { entry =>
            let val, typed = json::as_string(json::member(entry, "value"));
            if !typed || !value::fields(entry, " name value _meta ") || !add_pair(items, value::text(entry, "name"), val, headers) { return false; }
        }
    }
    return emit_pairs(items, attributes, raw, headers);
}
